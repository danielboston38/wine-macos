/* Fake libusb-1.0 for testing Wine's USB drivers without hardware.
 *
 * Presents one virtual XGecu T48 (A466:0A53): one vendor-class interface with
 * bulk endpoints 01 02 03 81 82 83 and 64-byte packets.
 *
 *   write to 01        queues a 64-byte packet on 81 whose byte 6 is 7
 *   write to 02        queues the same data on 82, in 64-byte packets
 *   write SHORT to 03  only three bytes are sent, without an error
 *   write UNPLUG to 03 the device leaves, and returns one second later
 *   read 83            never completes until it is cancelled
 *
 * Like the real library on macOS, a transfer on an unclaimed interface is
 * refused, a packet that does not fit the buffer is lost with an overflow, and
 * callbacks run only inside libusb_handle_events(). A cancelled transfer ends
 * some time after libusb_cancel_transfer() returns.
 *
 * $FAKE_USB_LOG names a file that gets one line per open, close, claim and
 * release. While "$FAKE_USB_LOG.busy" exists, claims fail. */

#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#include "libusb.h"

#define PACKET_SIZE 64
#define MAX_TRANSFERS 256

struct libusb_device
{
    bool present;
};

struct libusb_device_handle
{
    struct libusb_device *dev;
    bool claimed;
};

struct packet
{
    struct packet *next;
    int len;
    unsigned char data[PACKET_SIZE];
};

static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;

static struct libusb_device *device;
static struct packet *in_queues[4]; /* packets the device wants to send, by endpoint number */

static struct libusb_transfer *pending[MAX_TRANSFERS], *done[MAX_TRANSFERS];
static int pending_count, done_count;

static libusb_hotplug_callback_fn hotplug_cb;
static void *hotplug_data;
static struct libusb_device *left_device;
static struct timespec return_time;
static bool returning, interrupted;

static const struct libusb_device_descriptor device_desc =
{
    .bLength = 18, .bDescriptorType = LIBUSB_DT_DEVICE, .bcdUSB = 0x200, .bDeviceClass = 0xff,
    .bMaxPacketSize0 = 64, .idVendor = 0xa466, .idProduct = 0x0a53, .bcdDevice = 0x100,
    .bNumConfigurations = 1,
};

#define ENDPOINT(address) 7, LIBUSB_DT_ENDPOINT, address, LIBUSB_TRANSFER_TYPE_BULK, PACKET_SIZE, 0, 0
static const unsigned char config_desc[] =
{
    9, LIBUSB_DT_CONFIG, 9 + 9 + 6 * 7, 0, 1, 1, 0, 0x80, 250,
    9, LIBUSB_DT_INTERFACE, 0, 0, 6, 0xff, 0, 0, 0,
    ENDPOINT(0x01), ENDPOINT(0x81), ENDPOINT(0x02), ENDPOINT(0x82), ENDPOINT(0x03), ENDPOINT(0x83),
};

static void log_line(const char *line)
{
    const char *path = getenv("FAKE_USB_LOG");
    FILE *file;

    if (!path || !(file = fopen(path, "a"))) return;
    fprintf(file, "%s\n", line);
    fclose(file);
}

static bool is_busy(void)
{
    const char *path = getenv("FAKE_USB_LOG");
    char busy[1024];

    if (!path) return false;
    snprintf(busy, sizeof(busy), "%s.busy", path);
    return !access(busy, F_OK);
}

static void finish(struct libusb_transfer *transfer, enum libusb_transfer_status status)
{
    transfer->status = status;
    if (done_count == MAX_TRANSFERS) abort();
    done[done_count++] = transfer;
    pthread_cond_broadcast(&cond);
}

static void remove_pending(int i)
{
    memmove(pending + i, pending + i + 1, (--pending_count - i) * sizeof(*pending));
}

static void queue_packets(int ep, const unsigned char *data, int len)
{
    struct packet **tail = &in_queues[ep], *packet;

    while (*tail) tail = &(*tail)->next;
    while (len > 0)
    {
        packet = calloc(1, sizeof(*packet));
        packet->len = len < PACKET_SIZE ? len : PACKET_SIZE;
        memcpy(packet->data, data, packet->len);
        data += packet->len;
        len -= packet->len;
        *tail = packet;
        tail = &packet->next;
    }
}

static void clear_queues(void)
{
    struct packet *packet;
    int i;

    for (i = 0; i < 4; ++i)
    {
        while ((packet = in_queues[i]))
        {
            in_queues[i] = packet->next;
            free(packet);
        }
    }
}

/* Give queued packets to waiting reads, oldest read first. */
static void feed_reads(void)
{
    int i = 0;

    while (i < pending_count)
    {
        struct libusb_transfer *transfer = pending[i];
        struct packet **queue = &in_queues[transfer->endpoint & 0xf], *packet;
        enum libusb_transfer_status status = LIBUSB_TRANSFER_COMPLETED;
        bool complete = false;

        while (!complete && (packet = *queue))
        {
            *queue = packet->next;
            if (packet->len > transfer->length - transfer->actual_length)
            {
                status = LIBUSB_TRANSFER_OVERFLOW;
                complete = true;
            }
            else
            {
                memcpy(transfer->buffer + transfer->actual_length, packet->data, packet->len);
                transfer->actual_length += packet->len;
                complete = packet->len < PACKET_SIZE || transfer->actual_length == transfer->length;
            }
            free(packet);
        }

        if (complete)
        {
            remove_pending(i);
            finish(transfer, status);
        }
        else ++i;
    }
}

static void unplug(void)
{
    device->present = false;
    left_device = device;
    device = NULL;
    while (pending_count)
    {
        struct libusb_transfer *transfer = pending[0];
        remove_pending(0);
        finish(transfer, LIBUSB_TRANSFER_NO_DEVICE);
    }
    clear_queues();
    clock_gettime(CLOCK_REALTIME, &return_time);
    ++return_time.tv_sec;
    returning = true;
}

static void device_write(int ep, const unsigned char *data, int len)
{
    unsigned char reply[PACKET_SIZE] = {0};

    if (ep == 1)
    {
        reply[6] = 7;
        queue_packets(1, reply, sizeof(reply));
    }
    else if (ep == 2)
        queue_packets(2, data, len);
    else if (len == 6 && !memcmp(data, "UNPLUG", 6))
        unplug();
}

static void control_request(struct libusb_transfer *transfer)
{
    struct libusb_control_setup *setup = (struct libusb_control_setup *)transfer->buffer;
    const void *data = NULL;
    int len = 0;

    if (setup->bmRequestType == LIBUSB_ENDPOINT_IN && setup->bRequest == LIBUSB_REQUEST_GET_DESCRIPTOR)
    {
        if (setup->wValue >> 8 == LIBUSB_DT_DEVICE) { data = &device_desc; len = 18; }
        if (setup->wValue >> 8 == LIBUSB_DT_CONFIG) { data = config_desc; len = sizeof(config_desc); }
    }

    if (!data)
    {
        finish(transfer, LIBUSB_TRANSFER_STALL);
        return;
    }
    if (len > setup->wLength) len = setup->wLength;
    memcpy(transfer->buffer + LIBUSB_CONTROL_SETUP_SIZE, data, len);
    transfer->actual_length = len;
    finish(transfer, LIBUSB_TRANSFER_COMPLETED);
}

int LIBUSB_CALL libusb_init(libusb_context **ctx)
{
    pthread_mutex_lock(&mutex);
    if (!device)
    {
        device = calloc(1, sizeof(*device));
        device->present = true;
    }
    pthread_mutex_unlock(&mutex);
    return 0;
}

void LIBUSB_CALL libusb_exit(libusb_context *ctx) {}

const char * LIBUSB_CALL libusb_strerror(int error)
{
    static _Thread_local char buffer[32];
    snprintf(buffer, sizeof(buffer), "fake error %d", error);
    return buffer;
}

int LIBUSB_CALL libusb_hotplug_register_callback(libusb_context *ctx, int events, int flags, int vendor,
        int product, int dev_class, libusb_hotplug_callback_fn cb, void *user_data,
        libusb_hotplug_callback_handle *handle)
{
    hotplug_cb = cb;
    hotplug_data = user_data;
    if (handle) *handle = 1;
    if (flags & LIBUSB_HOTPLUG_ENUMERATE)
        cb(ctx, device, LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED, user_data);
    return 0;
}

void LIBUSB_CALL libusb_hotplug_deregister_callback(libusb_context *ctx, libusb_hotplug_callback_handle handle)
{
    hotplug_cb = NULL;
}

void LIBUSB_CALL libusb_interrupt_event_handler(libusb_context *ctx)
{
    pthread_mutex_lock(&mutex);
    interrupted = true;
    pthread_cond_broadcast(&cond);
    pthread_mutex_unlock(&mutex);
}

static bool is_return_time(void)
{
    struct timespec now;

    if (!returning) return false;
    clock_gettime(CLOCK_REALTIME, &now);
    return now.tv_sec > return_time.tv_sec
            || (now.tv_sec == return_time.tv_sec && now.tv_nsec >= return_time.tv_nsec);
}

int LIBUSB_CALL libusb_handle_events(libusb_context *ctx)
{
    struct libusb_transfer *finished[MAX_TRANSFERS];
    struct libusb_device *left, *arrived = NULL;
    int i, count;

    pthread_mutex_lock(&mutex);
    while (!done_count && !left_device && !interrupted && !is_return_time())
    {
        if (returning) pthread_cond_timedwait(&cond, &mutex, &return_time);
        else pthread_cond_wait(&cond, &mutex);
    }
    interrupted = false;
    count = done_count;
    memcpy(finished, done, count * sizeof(*done));
    done_count = 0;
    left = left_device;
    left_device = NULL;
    if (!left && is_return_time())
    {
        returning = false;
        arrived = device = calloc(1, sizeof(*device));
        device->present = true;
    }
    pthread_mutex_unlock(&mutex);

    for (i = 0; i < count; ++i)
    {
        struct libusb_transfer *transfer = finished[i];
        uint8_t flags = transfer->flags;

        if (transfer->status == LIBUSB_TRANSFER_CANCELLED) usleep(200000);
        transfer->callback(transfer);
        if (flags & LIBUSB_TRANSFER_FREE_TRANSFER) libusb_free_transfer(transfer);
    }
    if (left && hotplug_cb) hotplug_cb(ctx, left, LIBUSB_HOTPLUG_EVENT_DEVICE_LEFT, hotplug_data);
    if (arrived && hotplug_cb) hotplug_cb(ctx, arrived, LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED, hotplug_data);
    return 0;
}

int LIBUSB_CALL libusb_get_device_descriptor(libusb_device *dev, struct libusb_device_descriptor *desc)
{
    *desc = device_desc;
    return 0;
}

int LIBUSB_CALL libusb_get_active_config_descriptor(libusb_device *dev, struct libusb_config_descriptor **ret)
{
    static struct libusb_endpoint_descriptor endpoints[6];
    static struct libusb_interface_descriptor setting =
    {
        .bLength = 9, .bDescriptorType = LIBUSB_DT_INTERFACE, .bNumEndpoints = 6,
        .bInterfaceClass = 0xff, .endpoint = endpoints,
    };
    static struct libusb_interface interface = { .altsetting = &setting, .num_altsetting = 1 };
    static struct libusb_config_descriptor config =
    {
        .bLength = 9, .bDescriptorType = LIBUSB_DT_CONFIG, .wTotalLength = sizeof(config_desc),
        .bNumInterfaces = 1, .bConfigurationValue = 1, .interface = &interface,
    };
    int i;

    for (i = 0; i < 6; ++i) memcpy(&endpoints[i], config_desc + 18 + 7 * i, 7);
    *ret = &config;
    return 0;
}

void LIBUSB_CALL libusb_free_config_descriptor(struct libusb_config_descriptor *config) {}
uint8_t LIBUSB_CALL libusb_get_bus_number(libusb_device *dev) { return 1; }
uint8_t LIBUSB_CALL libusb_get_port_number(libusb_device *dev) { return 1; }
libusb_device * LIBUSB_CALL libusb_get_device(libusb_device_handle *handle) { return handle->dev; }

int LIBUSB_CALL libusb_open(libusb_device *dev, libusb_device_handle **handle)
{
    *handle = calloc(1, sizeof(**handle));
    (*handle)->dev = dev;
    log_line("open");
    return 0;
}

/* The handle and device are leaked on purpose, so that late use is harmless
 * here and visible in the log. */
void LIBUSB_CALL libusb_close(libusb_device_handle *handle)
{
    log_line("close");
}

int LIBUSB_CALL libusb_claim_interface(libusb_device_handle *handle, int interface)
{
    if (interface) return LIBUSB_ERROR_NOT_FOUND;
    if (is_busy()) return LIBUSB_ERROR_ACCESS;
    if (!handle->dev->present) return LIBUSB_ERROR_NO_DEVICE;
    pthread_mutex_lock(&mutex);
    if (!handle->claimed) log_line("claim");
    handle->claimed = true;
    pthread_mutex_unlock(&mutex);
    return 0;
}

int LIBUSB_CALL libusb_release_interface(libusb_device_handle *handle, int interface)
{
    int ret = LIBUSB_ERROR_NOT_FOUND;

    pthread_mutex_lock(&mutex);
    if (handle->claimed)
    {
        log_line("release");
        handle->claimed = false;
        if (handle->dev->present) clear_queues();
        ret = 0;
    }
    pthread_mutex_unlock(&mutex);
    return ret;
}

int LIBUSB_CALL libusb_set_configuration(libusb_device_handle *handle, int configuration) { return 0; }

static bool endpoint_exists(unsigned char endpoint)
{
    return !(endpoint & 0x70) && (endpoint & 0xf) >= 1 && (endpoint & 0xf) <= 3;
}

int LIBUSB_CALL libusb_clear_halt(libusb_device_handle *handle, unsigned char endpoint)
{
    return handle->claimed && endpoint_exists(endpoint) ? 0 : LIBUSB_ERROR_NOT_FOUND;
}

struct libusb_transfer * LIBUSB_CALL libusb_alloc_transfer(int iso_packets)
{
    return calloc(1, sizeof(struct libusb_transfer));
}

void LIBUSB_CALL libusb_free_transfer(struct libusb_transfer *transfer)
{
    if (!transfer) return;
    if (transfer->flags & LIBUSB_TRANSFER_FREE_BUFFER) free(transfer->buffer);
    free(transfer);
}

int LIBUSB_CALL libusb_submit_transfer(struct libusb_transfer *transfer)
{
    int ret = 0;

    pthread_mutex_lock(&mutex);
    transfer->actual_length = 0;
    if (!transfer->dev_handle->dev->present)
        ret = LIBUSB_ERROR_NO_DEVICE;
    else if (transfer->type == LIBUSB_TRANSFER_TYPE_CONTROL)
        control_request(transfer);
    else if (!transfer->dev_handle->claimed || !endpoint_exists(transfer->endpoint))
        ret = LIBUSB_ERROR_NOT_FOUND;
    else if (transfer->endpoint & LIBUSB_ENDPOINT_IN)
    {
        if (pending_count == MAX_TRANSFERS) abort();
        pending[pending_count++] = transfer;
        feed_reads();
    }
    else
    {
        transfer->actual_length = transfer->length;
        if (transfer->length == 5 && !memcmp(transfer->buffer, "SHORT", 5)) transfer->actual_length = 3;
        finish(transfer, LIBUSB_TRANSFER_COMPLETED);
        device_write(transfer->endpoint, transfer->buffer, transfer->length);
        feed_reads();
    }
    pthread_mutex_unlock(&mutex);
    return ret;
}

int LIBUSB_CALL libusb_cancel_transfer(struct libusb_transfer *transfer)
{
    int i, ret = LIBUSB_ERROR_NOT_FOUND;

    pthread_mutex_lock(&mutex);
    for (i = 0; i < pending_count; ++i)
    {
        if (pending[i] != transfer) continue;
        remove_pending(i);
        finish(transfer, LIBUSB_TRANSFER_CANCELLED);
        ret = 0;
        break;
    }
    pthread_mutex_unlock(&mutex);
    return ret;
}

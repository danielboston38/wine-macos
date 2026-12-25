/* Checks the fake libusb itself: refusal before a claim, then a loopback. */
#include <stdio.h>
#include <string.h>

#include "libusb.h"

static libusb_device *dev;
static int completed;

static int LIBUSB_CALL on_hotplug(libusb_context *ctx, libusb_device *device, libusb_hotplug_event event, void *data)
{
    dev = device;
    return 0;
}

static void LIBUSB_CALL on_transfer(struct libusb_transfer *transfer) { ++completed; }

int main(void)
{
    unsigned char out[100], in[128] = {0};
    struct libusb_transfer *write = libusb_alloc_transfer(0), *read = libusb_alloc_transfer(0);
    libusb_device_handle *handle;
    int i, before;

    for (i = 0; i < 100; ++i) out[i] = i;
    libusb_init(NULL);
    libusb_hotplug_register_callback(NULL, LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED, LIBUSB_HOTPLUG_ENUMERATE,
            LIBUSB_HOTPLUG_MATCH_ANY, LIBUSB_HOTPLUG_MATCH_ANY, LIBUSB_HOTPLUG_MATCH_ANY, on_hotplug, NULL, NULL);
    libusb_open(dev, &handle);
    libusb_fill_bulk_transfer(write, handle, 0x02, out, sizeof(out), on_transfer, NULL, 0);
    libusb_fill_bulk_transfer(read, handle, 0x82, in, sizeof(in), on_transfer, NULL, 0);
    before = libusb_submit_transfer(write);
    libusb_claim_interface(handle, 0);
    libusb_submit_transfer(read);
    libusb_submit_transfer(write);
    while (completed < 2) libusb_handle_events(NULL);
    printf("unclaimed=%d read=%d same=%d\n", before, read->actual_length, !memcmp(in, out, sizeof(out)));
    return 0;
}

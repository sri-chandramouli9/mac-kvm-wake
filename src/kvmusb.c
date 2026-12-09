// USB vendor control requests to the Cable Matters 201478 KVM (VIA Labs VL822 controller).
// Protocol taken from the vendor app "Cable Matters USB-C Switch" (com.vli.ekvm),
// routine _Switch_VL822_UpperPort:
//   open device (plain USBDeviceOpen; any error aborts)
//   IN  0xC0 0xF8 wValue 0x008F wIndex 0 wLength 1
//   IN  0xC0 0xF5 wValue 0x0000 wIndex 0 wLength 1      -> bit0 = active port
//   OUT 0x40 0xF5 wValue 0x0000 wIndex <port> wLength 0
//   close, release
// Differences from the vendor, on purpose: both reads must succeed with exactly 1 byte
// before the OUT is sent; an explicit target that is already active sends nothing.
#include <stdio.h>
#include <string.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include "shim.h"

typedef IOUSBDeviceInterface245 **Dev;
// The vendor app uses the SDK default of 5000 ms per request. The VL822 answers in a few ms, so
// shorter timeouts only matter when something is wrong, and keep a hotkey from hanging ~15 s.
#define READ_TIMEOUT_MS   1000
#define SWITCH_TIMEOUT_MS 2000

static CFMutableDictionaryRef matching(uint16_t vid, uint16_t pid) {
    CFMutableDictionaryRef d = IOServiceMatching("IOUSBHostDevice");
    if (!d) return NULL;
    int v = vid, p = pid;
    CFNumberRef nv = CFNumberCreate(NULL, kCFNumberIntType, &v);
    CFNumberRef np = CFNumberCreate(NULL, kCFNumberIntType, &p);
    if (!nv || !np) { if (nv) CFRelease(nv); if (np) CFRelease(np); CFRelease(d); return NULL; }
    CFDictionarySetValue(d, CFSTR("idVendor"), nv);
    CFDictionarySetValue(d, CFSTR("idProduct"), np);
    CFRelease(nv); CFRelease(np);
    return d;
}

int kvm_count(uint16_t vid, uint16_t pid) {
    io_iterator_t it = 0;
    CFMutableDictionaryRef d = matching(vid, pid);
    if (!d) return -1;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, d, &it) != KERN_SUCCESS) return -1;  // consumes d
    int n = 0; io_object_t o;
    while ((o = IOIteratorNext(it))) { n++; IOObjectRelease(o); }
    IOObjectRelease(it);
    return n;
}

// Opens the single matching device exactly like the vendor. Returns KVM_OK or KVM_NOT_SENT.
static int open_dev(uint16_t vid, uint16_t pid, Dev *out, char *err, size_t n) {
    *out = NULL;
    io_iterator_t it = 0;
    CFMutableDictionaryRef d = matching(vid, pid);
    if (!d || IOServiceGetMatchingServices(kIOMainPortDefault, d, &it) != KERN_SUCCESS) {
        snprintf(err, n, "IOServiceGetMatchingServices failed"); return KVM_NOT_SENT;
    }
    io_object_t svc = IOIteratorNext(it), extra = svc ? IOIteratorNext(it) : 0;
    IOObjectRelease(it);
    if (!svc) {
        snprintf(err, n, "KVM control device %04x:%04x not visible (this Mac doesn't have the KVM's USB right now)", vid, pid);
        return KVM_ABSENT;
    }
    if (extra) {
        IOObjectRelease(extra); IOObjectRelease(svc);
        snprintf(err, n, "more than one %04x:%04x device; refusing to guess", vid, pid); return KVM_NOT_SENT;
    }

    IOCFPlugInInterface **plug = NULL; SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || !plug) {
        snprintf(err, n, "matched but can't create USB plug-in (0x%08x)", (unsigned)kr); return KVM_NOT_SENT;
    }
    Dev dev = NULL;
    HRESULT hr = (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID245), (LPVOID *)&dev);
    (*plug)->Release(plug);                                   // vendor releases the plug-in here too
    if (hr || !dev) { snprintf(err, n, "QueryInterface failed (0x%08x)", (unsigned)hr); return KVM_NOT_SENT; }

    IOReturn r = (*dev)->USBDeviceOpen(dev);
    if (r != kIOReturnSuccess) {
        (*dev)->Release(dev);
        if (r == kIOReturnExclusiveAccess)
            snprintf(err, n, "KVM busy: another program has it open (quit the Cable Matters app)");
        else
            snprintf(err, n, "USBDeviceOpen failed (0x%08x)", (unsigned)r);
        return KVM_NOT_SENT;
    }
    *out = dev;
    return KVM_OK;
}

static void close_dev(Dev dev) {
    (*dev)->USBDeviceClose(dev);
    (*dev)->Release(dev);
}

static IOReturn request(Dev dev, uint8_t type, uint8_t req, uint16_t wValue, uint16_t wIndex,
                        uint16_t len, void *data, UInt32 timeout_ms) {
    IOUSBDevRequestTO r = {0};
    r.bmRequestType = type; r.bRequest = req; r.wValue = wValue; r.wIndex = wIndex;
    r.wLength = len; r.pData = data; r.noDataTimeout = timeout_ms; r.completionTimeout = timeout_ms;
    IOReturn rc = (*dev)->DeviceRequestTO(dev, &r);
    if (rc == kIOReturnSuccess && r.wLenDone != len) rc = kIOReturnUnderrun;
    return rc;
}

// F8 then F5, both must return exactly one byte.
static int read_port(Dev dev, uint8_t *raw, char *err, size_t n) {
    uint8_t b = 0;
    IOReturn r = request(dev, 0xC0, 0xF8, 0x008F, 0, 1, &b, READ_TIMEOUT_MS);
    if (r) { snprintf(err, n, "preflight read 0xF8/0x008F failed (0x%08x)", (unsigned)r); return KVM_NOT_SENT; }
    r = request(dev, 0xC0, 0xF5, 0x0000, 0, 1, &b, READ_TIMEOUT_MS);
    if (r) { snprintf(err, n, "port read 0xF5/0x0000 failed (0x%08x)", (unsigned)r); return KVM_NOT_SENT; }
    *raw = b;
    return KVM_OK;
}

int kvm_status(uint16_t vid, uint16_t pid, uint8_t *raw, char *err, size_t n) {
    Dev dev;
    int rc = open_dev(vid, pid, &dev, err, n);
    if (rc != KVM_OK) return rc;
    rc = read_port(dev, raw, err, n);
    close_dev(dev);
    return rc;
}

int kvm_switch(uint16_t vid, uint16_t pid, int target, uint8_t *before, uint8_t *sent,
               char *err, size_t n) {
    if (target < -1 || target > 1) { snprintf(err, n, "bad target"); return KVM_NOT_SENT; }
    Dev dev;
    int rc = open_dev(vid, pid, &dev, err, n);
    if (rc != KVM_OK) return rc;
    uint8_t raw = 0;
    rc = read_port(dev, &raw, err, n);
    if (rc != KVM_OK) { close_dev(dev); return rc; }
    *before = raw & 1;
    uint8_t port = target < 0 ? (uint8_t)((raw & 1) ^ 1) : (uint8_t)target;
    *sent = port;
    if (target >= 0 && port == (raw & 1)) { close_dev(dev); return KVM_NOOP; }

    IOReturn r = request(dev, 0x40, 0xF5, 0x0000, port, 0, NULL, SWITCH_TIMEOUT_MS);
    close_dev(dev);   // may fail harmlessly if the switch already detached us
    if (r) {
        // The switch can drop the link carrying its own reply. Never retry.
        snprintf(err, n, "switch request returned 0x%08x after sending", (unsigned)r);
        return KVM_UNCERTAIN;
    }
    return KVM_OK;
}

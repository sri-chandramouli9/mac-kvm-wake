#pragma once
// Declarations Swift can't get from the public SDK.
#include <stdint.h>
#include <stddef.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOReturn.h>

// ---- IOPMConnection (exported by IOKit; declared in Apple's IOPMLibPrivate.h) ----
typedef const struct __IOPMConnection *IOPMConnection;
typedef uint32_t IOPMConnectionMessageToken;
typedef uint32_t IOPMCapabilityBits;
typedef void (*IOPMEventHandlerType)(void *param, IOPMConnection connection,
                                     IOPMConnectionMessageToken token,
                                     IOPMCapabilityBits eventDescriptor);
IOReturn IOPMConnectionCreate(CFStringRef myName, IOPMCapabilityBits interests,
                              IOPMConnection *newConnection);
IOReturn IOPMConnectionSetNotification(IOPMConnection c, void *param, IOPMEventHandlerType handler);
IOReturn IOPMConnectionScheduleWithRunLoop(IOPMConnection c, CFRunLoopRef rl, CFStringRef mode);
IOReturn IOPMConnectionAcknowledgeEvent(IOPMConnection c, IOPMConnectionMessageToken token);

// ---- KVM USB control (kvmusb.c) ----
enum {
    KVM_OK = 0,          // request(s) completed over USB (a switch is still not verified end to end)
    KVM_NOT_SENT = 1,    // nothing was sent to change state (busy, preflight failed, ambiguous...)
    KVM_UNCERTAIN = 2,   // switch request was submitted but returned an error: outcome unknown
    KVM_ABSENT = 3,      // control device not visible from this Mac
    KVM_NOOP = 4,        // explicit target already active; nothing sent
};
// raw = the F5 byte (bit0 = active port).
int kvm_status(uint16_t vid, uint16_t pid, uint8_t *raw, char *err, size_t errlen);
// target: 0 or 1, or -1 to toggle. One open: F8 read, F5 read, at most one OUT.
int kvm_switch(uint16_t vid, uint16_t pid, int target, uint8_t *before, uint8_t *sent,
               char *err, size_t errlen);
// Number of matching devices currently visible (-1 on error).
int kvm_count(uint16_t vid, uint16_t pid);

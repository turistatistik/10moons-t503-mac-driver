// Reads USB string descriptors from the T503 (08F2:6811). Some tablets from this family
// switch into a vendor "driver mode" when particular string indexes (e.g. 100, 200) are read.
#include <stdio.h>
#include <stdlib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/IOCFPlugIn.h>

int main(int argc, char **argv) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    int vid = 0x08F2, pid = 0x6811;
    CFDictionarySetValue(match, CFSTR(kUSBVendorID), CFNumberCreate(NULL, kCFNumberIntType, &vid));
    CFDictionarySetValue(match, CFSTR(kUSBProductID), CFNumberCreate(NULL, kCFNumberIntType, &pid));
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!svc) { printf("tablet not found\n"); return 1; }

    IOCFPlugInInterface **plug = NULL; SInt32 score;
    if (IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score) || !plug) {
        printf("no plugin\n"); return 1;
    }
    IOUSBDeviceInterface **dev = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&dev);
    (*plug)->Release(plug);

    for (int i = 1; i < argc; i++) {
        int idx = atoi(argv[i]);
        UInt8 buf[256] = {0};
        IOUSBDevRequest req = {
            .bmRequestType = USBmakebmRequestType(kUSBIn, kUSBStandard, kUSBDevice),
            .bRequest = kUSBRqGetDescriptor,
            .wValue = (kUSBStringDesc << 8) | idx,
            .wIndex = 0x0409, .wLength = sizeof(buf), .pData = buf,
        };
        IOReturn r = (*dev)->DeviceRequest(dev, &req);
        printf("string %3d: ret=0x%08x len=%u  ", idx, r, (unsigned)req.wLenDone);
        for (UInt32 j = 0; j < req.wLenDone; j++) printf("%02x ", buf[j]);
        printf(" | ");
        for (UInt32 j = 2; j + 1 < req.wLenDone; j += 2) putchar(buf[j] >= 32 && buf[j] < 127 ? buf[j] : '.');
        printf("\n");
    }
    return 0;
}

#include "CIOKitUSB.h"

CFUUIDRef CIOKitUSB_GetDeviceUserClientTypeID(void) {
    return kIOUSBDeviceUserClientTypeID;
}

CFUUIDRef CIOKitUSB_GetCFPlugInInterfaceID(void) {
    return kIOCFPlugInInterfaceID;
}

CFUUIDRef CIOKitUSB_GetDeviceInterfaceID(void) {
    return kIOUSBDeviceInterfaceID;
}

CFUUIDRef CIOKitUSB_GetInterfaceUserClientTypeID(void) {
    return kIOUSBInterfaceUserClientTypeID;
}

CFUUIDRef CIOKitUSB_GetInterfaceInterfaceID(void) {
    return kIOUSBInterfaceInterfaceID;
}

kern_return_t CIOKitUSB_CreatePlugInInterface(
    io_service_t service,
    CFUUIDRef plugInType,
    IOCFPlugInInterface ***plugIn,
    SInt32 *score)
{
    return IOCreatePlugInInterfaceForService(
        service,
        plugInType,
        kIOCFPlugInInterfaceID,
        plugIn,
        score
    );
}

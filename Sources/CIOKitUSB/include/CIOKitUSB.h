#ifndef CIOKitUSB_h
#define CIOKitUSB_h

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

/// Get the UUID for IOUSBDeviceUserClientType (wraps the C macro).
CFUUIDRef CIOKitUSB_GetDeviceUserClientTypeID(void);

/// Get the UUID for IOCFPlugInInterface (wraps the C macro).
CFUUIDRef CIOKitUSB_GetCFPlugInInterfaceID(void);

/// Get the UUID for IOUSBDeviceInterface (wraps the C macro).
CFUUIDRef CIOKitUSB_GetDeviceInterfaceID(void);

/// Get the UUID for IOUSBInterfaceUserClientType (wraps the C macro).
CFUUIDRef CIOKitUSB_GetInterfaceUserClientTypeID(void);

/// Get the UUID for IOUSBInterfaceInterface (wraps the C macro).
CFUUIDRef CIOKitUSB_GetInterfaceInterfaceID(void);

/// Create a plug-in interface for a USB service.
/// Returns kIOReturnSuccess on success. Caller must release plugIn.
kern_return_t CIOKitUSB_CreatePlugInInterface(
    io_service_t service,
    CFUUIDRef plugInType,
    IOCFPlugInInterface ***plugIn,
    SInt32 *score
);

#endif /* CIOKitUSB_h */

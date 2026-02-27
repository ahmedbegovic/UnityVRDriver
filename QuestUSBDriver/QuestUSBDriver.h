#ifndef QuestUSBDriver_h
#define QuestUSBDriver_h

/// QuestUSBDriver — DriverKit system extension for USB communication with Meta Quest headsets.
///
/// This driver matches Quest devices by USB VID 0x2833 and claims the ADB
/// interface (class 0xFF, subclass 0x42, protocol 0x01) for bulk data transfer.
///
/// Build Requirements:
/// - macOS 14.0+ SDK
/// - DriverKit SDK
/// - com.apple.developer.driverkit.transport.usb entitlement
/// - Developer ID signing for distribution
///
/// Note: During development, use the IOKit user-space fallback in USBTransport.swift
/// instead. This DriverKit extension is for production deployment only.

#include <stdint.h>
#include "QuestUSBProtocol.h"

// Forward declarations for DriverKit types
#ifdef __cplusplus
class IOUSBHostInterface;
class IOUSBHostPipe;
class IOBufferMemoryDescriptor;
#endif

/// Instance variables for the QuestUSBDriver.
struct QuestUSBDriver_IVars;

/// Initialize and start the driver for a matched Quest USB interface.
/// @param ivars Driver instance variables (allocated by the system).
/// @param interface The USB interface that matched our IOKitPersonalities.
/// @return kIOReturnSuccess on success.
#ifdef __cplusplus
extern "C" {
#endif

kern_return_t QuestUSBDriver_Start(struct QuestUSBDriver_IVars *ivars,
                                    void *interface);

/// Send data to the Quest via the bulk OUT endpoint.
/// @param ivars Driver instance variables.
/// @param data Pointer to data to send.
/// @param length Number of bytes to send.
/// @return kIOReturnSuccess on success.
kern_return_t QuestUSBDriver_Write(struct QuestUSBDriver_IVars *ivars,
                                    const void *data,
                                    uint32_t length);

/// Stop the driver and release all resources.
void QuestUSBDriver_Stop(struct QuestUSBDriver_IVars *ivars);

/// Called when an async read completes.
void QuestUSBDriver_ReadComplete(struct QuestUSBDriver_IVars *ivars,
                                  uint32_t bufferIndex,
                                  kern_return_t status,
                                  uint32_t bytesTransferred);

/// Called when an async write completes.
void QuestUSBDriver_WriteComplete(struct QuestUSBDriver_IVars *ivars,
                                   uint32_t bufferIndex,
                                   kern_return_t status,
                                   uint32_t bytesTransferred);

#ifdef __cplusplus
}
#endif

#endif /* QuestUSBDriver_h */

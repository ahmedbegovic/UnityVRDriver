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

#endif /* QuestUSBDriver_h */

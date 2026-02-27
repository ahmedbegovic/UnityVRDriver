import Foundation
import IOKit
import IOKit.usb
import CIOKitUSB
import os

/// USB transport using user-space IOKit APIs for Quest communication.
/// This is the development fallback — production uses the DriverKit .dext.
public final class USBTransport: @unchecked Sendable, TransportProtocol {
    private let logger = Logger(subsystem: "com.unitydriver", category: "usb")

    // Meta Quest USB Vendor ID
    public static let questVendorID: UInt16 = 0x2833

    // ADB interface identifiers
    private static let adbInterfaceClass: UInt16 = 0xFF    // Vendor-specific
    private static let adbInterfaceSubClass: UInt16 = 0x42 // ADB
    private static let adbInterfaceProtocol: UInt16 = 0x01

    private var deviceInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface>>?
    private var interfaceInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface>>?

    private var bulkInPipe: UInt8 = 0
    private var bulkOutPipe: UInt8 = 0

    private let readQueue = DispatchQueue(label: "com.unitydriver.usb.read", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.unitydriver.usb.write", qos: .userInteractive)

    private var _connectionState: ConnectionState = .disconnected
    private let stateLock = NSLock()

    private let readBufferSize = 16 * 1024  // 16KB per read

    // Channel continuations for delivering received data
    private var channelContinuations: [TransportChannel: AsyncStream<Data>.Continuation] = [:]
    private let continuationLock = NSLock()
    private var isReading = false

    public var connectionState: ConnectionState {
        stateLock.withLock { _connectionState }
    }

    public var currentBandwidth: UInt64 { 0 }
    public var roundTripTime: TimeInterval { 0 }

    public init() {}

    // MARK: - Connection

    public func connect() async throws {
        updateState(.connecting)
        logger.info("Scanning for Quest USB device (VID: 0x\(String(Self.questVendorID, radix: 16)))...")

        // Find the Quest device
        let matchingDict = IOServiceMatching(kIOUSBDeviceClassName) as NSMutableDictionary
        matchingDict[kUSBVendorID] = Self.questVendorID

        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &iterator)
        guard result == KERN_SUCCESS else {
            updateState(.error("IOKit matching failed"))
            throw TransportError.usbDeviceNotFound
        }
        defer { IOObjectRelease(iterator) }

        let device: io_service_t = IOIteratorNext(iterator)
        guard device != 0 else {
            updateState(.error("Quest not found on USB"))
            throw TransportError.usbDeviceNotFound
        }
        defer { IOObjectRelease(device) }

        logger.info("Found Quest USB device")

        // Get device interface
        try openDevice(device)

        // Find and open the ADB interface
        try findADBInterface()

        // Discover bulk endpoints
        try discoverEndpoints()

        updateState(.configuring)
        logger.info("USB transport ready: IN pipe=\(self.bulkInPipe), OUT pipe=\(self.bulkOutPipe)")

        // Start continuous read loop
        startReadLoop()

        updateState(.streaming)
    }

    public func disconnect() async {
        isReading = false
        continuationLock.withLock {
            for (_, continuation) in channelContinuations {
                continuation.finish()
            }
            channelContinuations.removeAll()
        }

        if let iface = interfaceInterface {
            iface.pointee.pointee.USBInterfaceClose(iface)
            _ = iface.pointee.pointee.Release(iface)
            interfaceInterface = nil
        }
        if let dev = deviceInterface {
            dev.pointee.pointee.USBDeviceClose(dev)
            _ = dev.pointee.pointee.Release(dev)
            deviceInterface = nil
        }
        updateState(.disconnected)
        logger.info("USB transport disconnected")
    }

    // MARK: - Send/Receive

    public func send(_ data: Data, channel: TransportChannel, priority: PacketPriority) async throws {
        guard let iface = interfaceInterface else {
            throw TransportError.notConnected
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async {
                data.withUnsafeBytes { rawBuf in
                    guard let ptr = rawBuf.baseAddress else {
                        continuation.resume(throwing: TransportError.usbTransferFailed(-1))
                        return
                    }
                    let mutablePtr = UnsafeMutableRawPointer(mutating: ptr)
                    let result = iface.pointee.pointee.WritePipe(
                        iface,
                        self.bulkOutPipe,
                        mutablePtr,
                        UInt32(data.count)
                    )
                    if result == KERN_SUCCESS {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: TransportError.usbTransferFailed(result))
                    }
                }
            }
        }
    }

    public func receive(channel: TransportChannel) -> AsyncStream<Data> {
        AsyncStream { continuation in
            self.continuationLock.withLock {
                self.channelContinuations[channel] = continuation
            }

            continuation.onTermination = { [weak self] _ in
                self?.continuationLock.withLock {
                    _ = self?.channelContinuations.removeValue(forKey: channel)
                }
            }
        }
    }

    // MARK: - Private

    private func updateState(_ state: ConnectionState) {
        stateLock.withLock { _connectionState = state }
    }

    private func openDevice(_ device: io_service_t) throws {
        var plugInRaw: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0

        let deviceTypeID = CIOKitUSB_GetDeviceUserClientTypeID()?.takeUnretainedValue()
        let kr = CIOKitUSB_CreatePlugInInterface(device, deviceTypeID, &plugInRaw, &score)
        guard kr == KERN_SUCCESS, let plugIn = plugInRaw else {
            throw TransportError.usbOpenFailed
        }
        defer { _ = plugIn.pointee?.pointee.Release(plugIn) }

        var deviceInterfacePtr: UnsafeMutableRawPointer?
        let usbDeviceInterfaceID = CFUUIDGetUUIDBytes(CIOKitUSB_GetDeviceInterfaceID()?.takeUnretainedValue())
        let queryResult = plugIn.pointee?.pointee.QueryInterface(
            plugIn,
            usbDeviceInterfaceID,
            &deviceInterfacePtr
        )
        guard queryResult == S_OK, let rawPtr = deviceInterfacePtr else {
            throw TransportError.usbOpenFailed
        }

        deviceInterface = rawPtr.assumingMemoryBound(
            to: UnsafeMutablePointer<IOUSBDeviceInterface>.self
        )

        let openResult = deviceInterface!.pointee.pointee.USBDeviceOpen(deviceInterface!)
        guard openResult == KERN_SUCCESS else {
            throw TransportError.usbOpenFailed
        }
    }

    private func findADBInterface() throws {
        guard let dev = deviceInterface else { throw TransportError.usbOpenFailed }

        var request = IOUSBFindInterfaceRequest(
            bInterfaceClass: Self.adbInterfaceClass,
            bInterfaceSubClass: Self.adbInterfaceSubClass,
            bInterfaceProtocol: Self.adbInterfaceProtocol,
            bAlternateSetting: 0
        )

        var iterator: io_iterator_t = 0
        let result = dev.pointee.pointee.CreateInterfaceIterator(dev, &request, &iterator)
        guard result == KERN_SUCCESS else {
            throw TransportError.usbOpenFailed
        }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        guard service != 0 else {
            logger.error("ADB interface not found on Quest device")
            throw TransportError.usbOpenFailed
        }
        defer { IOObjectRelease(service) }

        // Open the interface via plug-in
        var plugInRaw: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let ifaceTypeID = CIOKitUSB_GetInterfaceUserClientTypeID()?.takeUnretainedValue()
        let kr = CIOKitUSB_CreatePlugInInterface(service, ifaceTypeID, &plugInRaw, &score)
        guard kr == KERN_SUCCESS, let plugIn = plugInRaw else {
            throw TransportError.usbOpenFailed
        }
        defer { _ = plugIn.pointee?.pointee.Release(plugIn) }

        var ifacePtr: UnsafeMutableRawPointer?
        let ifaceID = CFUUIDGetUUIDBytes(CIOKitUSB_GetInterfaceInterfaceID()?.takeUnretainedValue())
        let qr = plugIn.pointee?.pointee.QueryInterface(plugIn, ifaceID, &ifacePtr)
        guard qr == S_OK, let rawPtr = ifacePtr else {
            throw TransportError.usbOpenFailed
        }

        interfaceInterface = rawPtr.assumingMemoryBound(
            to: UnsafeMutablePointer<IOUSBInterfaceInterface>.self
        )

        let openResult = interfaceInterface!.pointee.pointee.USBInterfaceOpen(interfaceInterface!)
        guard openResult == KERN_SUCCESS else {
            throw TransportError.usbOpenFailed
        }

        logger.info("Opened ADB interface on Quest")
    }

    private func discoverEndpoints() throws {
        guard let iface = interfaceInterface else { throw TransportError.usbOpenFailed }

        var numEndpoints: UInt8 = 0
        _ = iface.pointee.pointee.GetNumEndpoints(iface, &numEndpoints)
        logger.info("Interface has \(numEndpoints) endpoints")

        for i: UInt8 in 1...numEndpoints {
            var direction: UInt8 = 0
            var number: UInt8 = 0
            var transferType: UInt8 = 0
            var maxPacketSize: UInt16 = 0
            var interval: UInt8 = 0

            _ = iface.pointee.pointee.GetPipeProperties(
                iface, i, &direction, &number, &transferType, &maxPacketSize, &interval
            )

            // Bulk transfer type = 2
            if transferType == 2 {
                if direction == 1 { // IN
                    bulkInPipe = i
                    logger.info("Found bulk IN pipe \(i), maxPacket=\(maxPacketSize)")
                } else if direction == 0 { // OUT
                    bulkOutPipe = i
                    logger.info("Found bulk OUT pipe \(i), maxPacket=\(maxPacketSize)")
                }
            }
        }

        guard bulkInPipe != 0 && bulkOutPipe != 0 else {
            throw TransportError.usbOpenFailed
        }
    }

    private func startReadLoop() {
        isReading = true
        readQueue.async { [weak self] in
            guard let self, let iface = self.interfaceInterface else { return }

            let buffer = UnsafeMutableRawPointer.allocate(byteCount: self.readBufferSize, alignment: 1)
            defer { buffer.deallocate() }

            while self.isReading {
                var bytesRead = UInt32(self.readBufferSize)
                let result = iface.pointee.pointee.ReadPipe(
                    iface,
                    self.bulkInPipe,
                    buffer,
                    &bytesRead
                )

                guard result == KERN_SUCCESS, bytesRead > 0 else {
                    if result != KERN_SUCCESS && self.isReading {
                        self.logger.warning("USB read failed: \(result)")
                        usleep(1000) // 1ms backoff on error
                    }
                    continue
                }

                let data = Data(bytes: buffer, count: Int(bytesRead))
                self.dispatchReceivedData(data)
            }
        }
    }

    private func dispatchReceivedData(_ data: Data) {
        guard let header = QuestPacketHeader.deserialize(from: data) else {
            logger.warning("Received malformed packet (\(data.count) bytes)")
            return
        }

        let channel: TransportChannel
        switch header.type {
        case .handshake, .handshakeAck, .config, .configAck, .keepAlive, .disconnect:
            channel = .control
        case .videoConfig, .videoFrame, .videoIDRRequest:
            channel = .video
        case .headPose, .controllerState, .handTracking, .boundaryData:
            channel = .tracking
        case .audioData, .micData:
            channel = .audio
        case .timeSync, .timeSyncReply, .frameStats:
            channel = .stats
        }

        continuationLock.withLock {
            channelContinuations[channel]?.yield(data)
        }
    }
}

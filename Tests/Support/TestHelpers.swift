import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import Maskerade

final class AsyncGate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func open() {
        let waiters = state.withLockUnchecked { state -> [CheckedContinuation<Void, Never>] in
            state.isOpen = true
            let current = state.waiters
            state.waiters.removeAll()
            return current
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let shouldResume = state.withLockUnchecked { state -> Bool in
                if state.isOpen {
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }
}

enum TestHelpers {
    static func makeDisplay(
        id: CGDirectDisplayID = 1,
        uuid: String,
        name: String = "Display",
        width: Int = 3456,
        height: Int = 2234,
        scale: CGFloat = 2.0,
        menuBarHeightPx: Int = 74,
        isBuiltIn: Bool = false,
        isPrimary: Bool = false
    ) -> DisplayProfile {
        DisplayProfile(
            displayID: id,
            uuid: uuid,
            localizedName: name,
            pixelWidth: width,
            pixelHeight: height,
            backingScaleFactor: scale,
            menuBarHeightPx: menuBarHeightPx,
            isBuiltIn: isBuiltIn,
            isPrimary: isPrimary
        )
    }

    static func writePNG(
        to url: URL,
        width: Int = 16,
        height: Int = 16,
        r: CGFloat = 0.2,
        g: CGFloat = 0.4,
        b: CGFloat = 0.8
    ) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    @MainActor
    static func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(10),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: pollInterval)
        }
        return true
    }

    @MainActor
    static func assertEventually(
        _ message: String = "Condition was not satisfied before timeout",
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @MainActor () -> Bool
    ) async {
        let satisfied = await waitUntil(timeout: timeout, pollInterval: pollInterval, condition: condition)
        XCTAssertTrue(satisfied, message, file: file, line: line)
    }
}

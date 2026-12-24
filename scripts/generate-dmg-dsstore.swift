#!/usr/bin/env swift
import Darwin
import Foundation

struct IconPlacement {
    let name: String
    let x: UInt32
    let y: UInt32
}

struct WindowBounds {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var finderString: String {
        "{{\(x), \(y)}, {\(width), \(height)}}"
    }
}

struct Config {
    let mountPoint: String
    let volumeName: String
    let backgroundRelativePath: String
    let outputPath: String
    let windowBounds: WindowBounds
    let iconSize: Double
    let textSize: Double
    let icons: [IconPlacement]
}

func die(_ message: String, code: Int32 = 1) -> Never {
    fputs("Error: \(message)\n", stderr)
    exit(code)
}

func usage() {
    print("""
    Usage: generate-dmg-dsstore.swift --mount-point <dir> --volume-name <name> --background <relpath> [options]

    Options:
      --mount-point <dir>          Mounted DMG root directory
      --volume-name <name>         DMG volume name (e.g. Maskerade)
      --background <relpath>       Background image path relative to mount point (e.g. .background/background.tiff)
      --output <path>              Output .DS_Store path (defaults to <mount-point>/.DS_Store)
      --window-bounds <x,y,w,h>    Finder window bounds in Cocoa coordinates (default: 200,300,600,428)
      --icon-size <pt>             Icon size in points (default: 112)
      --text-size <pt>             Label text size in points (default: 13)
      --icon <name:x,y>            Icon placement (repeatable, e.g. Maskerade.app:165,228)
      -h, --help                   Show this help message
    """)
}

func parseWindowBounds(_ raw: String) -> WindowBounds {
    let parts = raw.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 4,
          let x = parts[0], let y = parts[1], let w = parts[2], let h = parts[3],
          w > 0, h > 0 else {
        die("invalid --window-bounds '\(raw)' (expected x,y,width,height with positive width and height)", code: 2)
    }
    return WindowBounds(x: x, y: y, width: w, height: h)
}

func parseIconPlacement(_ raw: String) -> IconPlacement {
    guard let colonIdx = raw.lastIndex(of: ":") else {
        die("invalid --icon '\(raw)' (expected name:x,y)", code: 2)
    }
    let name = String(raw[..<colonIdx])
    let coords = String(raw[raw.index(after: colonIdx)...])
    let parts = coords.split(separator: ",").map { UInt32($0.trimmingCharacters(in: .whitespaces)) }
    guard !name.isEmpty, parts.count == 2, let x = parts[0], let y = parts[1] else {
        die("invalid --icon '\(raw)' (expected name:x,y with non-negative integer coordinates)", code: 2)
    }
    return IconPlacement(name: name, x: x, y: y)
}

func parseArguments() -> Config {
    var mountPoint: String?
    var volumeName: String?
    var backgroundRelativePath: String?
    var outputPath: String?
    var windowBounds = WindowBounds(x: 200, y: 300, width: 600, height: 428)
    var iconSize = 112.0
    var textSize = 13.0
    var icons: [IconPlacement] = []
    var seenIcons = Set<String>()

    let args = CommandLine.arguments
    var index = 1
    while index < args.count {
        switch args[index] {
        case "--mount-point":
            index += 1
            guard index < args.count else { die("--mount-point requires a value", code: 2) }
            mountPoint = args[index]
        case "--volume-name":
            index += 1
            guard index < args.count else { die("--volume-name requires a value", code: 2) }
            volumeName = args[index]
        case "--background":
            index += 1
            guard index < args.count else { die("--background requires a value", code: 2) }
            backgroundRelativePath = args[index]
        case "--output":
            index += 1
            guard index < args.count, !args[index].isEmpty else {
                die("--output requires a non-empty value", code: 2)
            }
            outputPath = args[index]
        case "--window-bounds":
            index += 1
            guard index < args.count else { die("--window-bounds requires a value", code: 2) }
            windowBounds = parseWindowBounds(args[index])
        case "--icon-size":
            index += 1
            guard index < args.count, let v = Double(args[index]), v.isFinite, v > 0 else {
                die("--icon-size requires a finite positive number", code: 2)
            }
            iconSize = v
        case "--text-size":
            index += 1
            guard index < args.count, let v = Double(args[index]), v.isFinite, v > 0 else {
                die("--text-size requires a finite positive number", code: 2)
            }
            textSize = v
        case "--icon":
            index += 1
            guard index < args.count else { die("--icon requires a value", code: 2) }
            let placement = parseIconPlacement(args[index])
            guard seenIcons.insert(placement.name.lowercased()).inserted else {
                die("duplicate --icon name '\(placement.name)'", code: 2)
            }
            icons.append(placement)
        case "-h", "--help":
            usage()
            exit(0)
        default:
            die("unknown argument '\(args[index])'", code: 2)
        }
        index += 1
    }

    guard let mountPoint, !mountPoint.isEmpty else { die("--mount-point is required", code: 2) }
    guard let volumeName, !volumeName.isEmpty else { die("--volume-name is required", code: 2) }
    guard let backgroundRelativePath, !backgroundRelativePath.isEmpty else { die("--background is required", code: 2) }

    guard !backgroundRelativePath.hasPrefix("/") else {
        die("--background must be a relative path", code: 2)
    }
    let bgSegments = backgroundRelativePath.split(separator: "/", omittingEmptySubsequences: false)
    guard !bgSegments.isEmpty,
          bgSegments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        die("--background must not contain empty, '.', or '..' segments: '\(backgroundRelativePath)'", code: 2)
    }
    let normalizedBg = bgSegments.map(String.init).joined(separator: "/")

    let resolvedMount = URL(fileURLWithPath: mountPoint).standardizedFileURL.path
    let resolvedOutput = outputPath ?? URL(fileURLWithPath: resolvedMount).appendingPathComponent(".DS_Store").path

    return Config(
        mountPoint: resolvedMount,
        volumeName: volumeName,
        backgroundRelativePath: normalizedBg,
        outputPath: resolvedOutput,
        windowBounds: windowBounds,
        iconSize: iconSize,
        textSize: textSize,
        icons: icons
    )
}

// MARK: - Big-Endian Binary Helpers

extension Data {
    mutating func appendBE(_ value: UInt16) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendBE(_ value: Int16) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendBE(_ value: UInt32) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendFourCC(_ code: String) {
        let bytes = Array(code.utf8)
        guard bytes.count == 4 else {
            die("FourCC must be exactly 4 ASCII bytes: \(code)")
        }
        append(contentsOf: bytes)
    }

    mutating func appendPaddedPascalString(_ string: String, totalLength: Int) {
        let maxChars = totalLength - 1
        let raw = Array(string.utf8.prefix(maxChars))
        append(UInt8(raw.count))
        append(contentsOf: raw)
        if raw.count < maxChars {
            append(contentsOf: repeatElement(UInt8(0), count: maxChars - raw.count))
        }
    }

    mutating func appendUTF16BE(_ string: String) {
        for unit in string.utf16 {
            appendBE(unit)
        }
    }
}

// MARK: - Carbon Alias v2 Record

func hfsTimestamp(fromUnixSeconds seconds: Int64) -> UInt32 {
    // HFS+ epoch is 1904-01-01 00:00:00 UTC (2,082,844,800 seconds before Unix epoch).
    let hfsEpochOffset: Int64 = 2_082_844_800
    let combined = seconds + hfsEpochOffset
    if combined < 0 { return 0 }
    return UInt32(truncatingIfNeeded: combined)
}

func statFile(_ path: String) -> stat {
    var st = stat()
    guard lstat(path, &st) == 0 else {
        die("failed to stat '\(path)': \(String(cString: strerror(errno)))")
    }
    return st
}

func buildAliasV2(mountPoint: String, volumeName: String, relativePath: String) -> Data {
    let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
    let fileURL = mountURL.appendingPathComponent(relativePath)
    let filePath = fileURL.path
    let parentURL = fileURL.deletingLastPathComponent()

    let fileStat = statFile(filePath)
    let parentStat = statFile(parentURL.path)
    let mountStat = statFile(mountPoint)

    let volCreationDate: UInt32
    if let values = try? mountURL.resourceValues(forKeys: [.volumeCreationDateKey]),
       let date = values.volumeCreationDate {
        volCreationDate = hfsTimestamp(fromUnixSeconds: Int64(date.timeIntervalSince1970))
    } else {
        volCreationDate = hfsTimestamp(fromUnixSeconds: Int64(mountStat.st_birthtimespec.tv_sec))
    }

    let fileCreationDate = hfsTimestamp(fromUnixSeconds: Int64(fileStat.st_birthtimespec.tv_sec))
    let dirCNID = UInt32(truncatingIfNeeded: parentStat.st_ino)
    let fileCNID = UInt32(truncatingIfNeeded: fileStat.st_ino)

    let components = relativePath.split(separator: "/").map(String.init)
    let fileName = components.last ?? relativePath
    let parentName = components.count >= 2 ? components[components.count - 2] : volumeName

    // Collect intermediate directory CNIDs from parent up to (excluding) mount root.
    var cnidChain: [UInt32] = []
    if components.count >= 2 {
        var cursor = parentURL
        for _ in 0..<(components.count - 1) {
            cnidChain.append(UInt32(truncatingIfNeeded: statFile(cursor.path).st_ino))
            cursor.deleteLastPathComponent()
        }
    }

    var extras = Data()
    func appendTag(_ tag: Int16, _ payload: Data) {
        extras.appendBE(tag)
        extras.appendBE(UInt16(payload.count))
        extras.append(payload)
        if payload.count % 2 != 0 {
            extras.append(0)
        }
    }

    // Tag 0: parent directory name
    appendTag(0, Data(parentName.utf8))

    // Tag 1: Carbon folder CNID path (innermost parent first)
    if !cnidChain.isEmpty {
        var cnids = Data()
        for cnid in cnidChain {
            cnids.appendBE(cnid)
        }
        appendTag(1, cnids)
    }

    // Tag 2: Carbon colon-delimited path (<Volume>:<dir>:<file>)
    let carbonPath = ([volumeName] + components).joined(separator: ":")
    appendTag(2, Data(carbonPath.utf8))

    // Tag 14: UTF-16BE file name
    var utf16File = Data()
    utf16File.appendBE(UInt16(fileName.utf16.count))
    utf16File.appendUTF16BE(fileName)
    appendTag(14, utf16File)

    // Tag 15: UTF-16BE volume name
    var utf16Vol = Data()
    utf16Vol.appendBE(UInt16(volumeName.utf16.count))
    utf16Vol.appendUTF16BE(volumeName)
    appendTag(15, utf16Vol)

    // Tag 18: POSIX path relative to volume root
    let posixRelPath = "/" + relativePath
    appendTag(18, Data(posixRelPath.utf8))

    // Tag 19: Canonical volume mount point
    let canonicalMount = "/Volumes/\(volumeName)"
    appendTag(19, Data(canonicalMount.utf8))

    // End sentinel
    appendTag(-1, Data())

    let totalSize = 150 + extras.count
    guard totalSize <= Int(UInt16.max) else {
        die("alias record exceeds maximum size (\(totalSize) bytes)")
    }

    var alias = Data(capacity: totalSize)
    alias.appendBE(UInt32(0)) // user type
    alias.appendBE(UInt16(totalSize))
    alias.appendBE(UInt16(2)) // version 2
    alias.appendBE(UInt16(0)) // kind: file
    alias.appendPaddedPascalString(volumeName, totalLength: 28)
    alias.appendBE(volCreationDate)
    alias.append(contentsOf: "H+".utf8)
    alias.appendBE(UInt16(5)) // disk type: ejectable / disk image
    alias.appendBE(dirCNID)
    alias.appendPaddedPascalString(fileName, totalLength: 64)
    alias.appendBE(fileCNID)
    alias.appendBE(fileCreationDate)
    alias.appendBE(UInt32(0)) // file type
    alias.appendBE(UInt32(0)) // file creator
    alias.appendBE(Int16(-1)) // nlvlFrom
    alias.appendBE(Int16(-1)) // nlvlTo
    alias.appendBE(UInt32(0x0000_0D02)) // volume attributes
    alias.appendBE(UInt16(0)) // volume filesystem id
    alias.append(contentsOf: repeatElement(UInt8(0), count: 10)) // reserved
    assert(alias.count == 150)
    alias.append(extras)
    return alias
}

// MARK: - DS_Store Records & B-Tree

enum DSRecordValue {
    case long(UInt32)
    case fourCC(String)
    case blob(Data)

    var dataType: String {
        switch self {
        case .long: return "long"
        case .fourCC: return "type"
        case .blob: return "blob"
        }
    }

    func encode(into data: inout Data) {
        data.appendFourCC(dataType)
        switch self {
        case .long(let v):
            data.appendBE(v)
        case .fourCC(let code):
            data.appendFourCC(code)
        case .blob(let payload):
            data.appendBE(UInt32(payload.count))
            data.append(payload)
        }
    }
}

struct DSRecord {
    let filename: String
    let type: String
    let value: DSRecordValue

    func serialized() -> Data {
        var out = Data()
        out.appendBE(UInt32(filename.utf16.count))
        out.appendUTF16BE(filename)
        out.appendFourCC(type)
        value.encode(into: &out)
        return out
    }

    static func lessThan(_ lhs: DSRecord, _ rhs: DSRecord) -> Bool {
        // .DS_Store orders B-tree keys by lowercased UTF-16 code units, then 4-byte ASCII type.
        let lUnits = lhs.filename.lowercased().utf16
        let rUnits = rhs.filename.lowercased().utf16
        if !lUnits.elementsEqual(rUnits) {
            return lUnits.lexicographicallyPrecedes(rUnits)
        }
        return lhs.type.utf8.lexicographicallyPrecedes(rhs.type.utf8)
    }
}

// MARK: - Bud1 Buddy Allocator

final class BuddyAllocator {
    static let maxOrder = 31
    static let minOrder = 5 // 32 bytes

    private var freeLists: [[UInt32]] = Array(repeating: [], count: 32)
    private(set) var blocks: [(address: UInt32, order: UInt32, data: Data)] = []

    init() {
        // Reserve [0, 32) for the Bud1 header; remaining 2^31 space starts as buddy-split free blocks.
        for order in Self.minOrder..<Self.maxOrder {
            freeLists[order] = [UInt32(1) << order]
        }
    }

    @discardableResult
    func allocate(size: Int, reserveSlotAt slot: Int? = nil) -> Int {
        var order = Self.minOrder
        while order < Self.maxOrder && (1 << order) < size {
            order += 1
        }
        guard order < Self.maxOrder else {
            die("block size too large: \(size)")
        }

        var foundOrder = order
        while foundOrder < Self.maxOrder && freeLists[foundOrder].isEmpty {
            foundOrder += 1
        }
        guard foundOrder < Self.maxOrder else {
            die("buddy allocator out of space")
        }

        let address = freeLists[foundOrder].removeFirst()
        while foundOrder > order {
            foundOrder -= 1
            let buddy = address + (UInt32(1) << foundOrder)
            freeLists[foundOrder].append(buddy)
            freeLists[foundOrder].sort()
        }

        let blockSize = 1 << order
        let entry = (address: address, order: UInt32(order), data: Data(count: blockSize))
        if let slot {
            blocks[slot] = entry
            return slot
        } else {
            blocks.append(entry)
            return blocks.count - 1
        }
    }

    func reserveSlot() -> Int {
        blocks.append((address: 0, order: 0, data: Data()))
        return blocks.count - 1
    }

    func writeBlock(_ id: Int, contents: Data) {
        let blockSize = 1 << Int(blocks[id].order)
        guard contents.count <= blockSize else {
            die("contents (\(contents.count)) exceed block \(id) size (\(blockSize))")
        }
        var padded = contents
        if padded.count < blockSize {
            padded.append(contentsOf: repeatElement(UInt8(0), count: blockSize - padded.count))
        }
        blocks[id].data = padded
    }

    func encodeFile(tocName: String, tocBlockID: Int, rootSlot: Int, headerHint: UInt32) -> Data {
        let paddedCount = ((blocks.count + 255) / 256) * 256
        // Root block contains header (8), offset table (paddedCount * 4), TOC (4 + 1 + name + 4),
        // plus 32 free-list buckets. Allocating the root block can split at most (maxOrder - minOrder)
        // buddy blocks, adding at most 1 UInt32 per order.
        let freeListBytes = freeLists.reduce(0) { $0 + 4 + $1.count * 4 }
        let maxSplitSlack = (Self.maxOrder - Self.minOrder) * 4
        let estimatedRootSize = 8 + paddedCount * 4 + 4 + 1 + tocName.utf8.count + 4 + freeListBytes + maxSplitSlack
        allocate(size: max(2048, estimatedRootSize), reserveSlotAt: rootSlot)

        var root = Data()
        root.appendBE(UInt32(blocks.count))
        root.appendBE(UInt32(0))
        for block in blocks {
            root.appendBE(block.address | block.order)
        }
        for _ in blocks.count..<paddedCount {
            root.appendBE(UInt32(0))
        }

        root.appendBE(UInt32(1)) // TOC count
        let tocBytes = Array(tocName.utf8)
        root.append(UInt8(tocBytes.count))
        root.append(contentsOf: tocBytes)
        root.appendBE(UInt32(tocBlockID))

        for order in 0..<32 {
            let list = freeLists[order]
            root.appendBE(UInt32(list.count))
            for addr in list {
                root.appendBE(addr)
            }
        }

        writeBlock(rootSlot, contents: root)

        let rootBlock = blocks[rootSlot]
        let rootSize = UInt32(1) << rootBlock.order
        let maxEnd = blocks.map { Int($0.address) + (1 << Int($0.order)) }.max() ?? 32
        var file = Data(count: 4 + maxEnd)

        // 4-byte alignment prefix + 32-byte Bud1 header.
        var header = Data(capacity: 36)
        header.appendBE(UInt32(1))
        header.appendFourCC("Bud1")
        header.appendBE(rootBlock.address)
        header.appendBE(rootSize)
        header.appendBE(rootBlock.address)
        header.appendBE(headerHint)
        header.append(contentsOf: repeatElement(UInt8(0), count: 12))
        file.replaceSubrange(0..<36, with: header)

        for block in blocks {
            let start = 4 + Int(block.address)
            let end = start + block.data.count
            file.replaceSubrange(start..<end, with: block.data)
        }

        return file
    }
}

func buildDSStore(records: [DSRecord]) -> Data {
    let pageSize = 4096
    let sorted = records.sorted(by: DSRecord.lessThan)
    let encodedRecords = sorted.map { $0.serialized() }

    let allocator = BuddyAllocator()
    let rootSlot = allocator.reserveSlot() // block 0: allocator root
    let dsdbSlot = allocator.allocate(size: 32) // block 1: DSDB superblock

    let singleLeafSize = 8 + encodedRecords.reduce(0) { $0 + $1.count }
    let rootNodeID: Int
    let treeHeight: UInt32
    let nodeCount: UInt32

    if singleLeafSize <= pageSize {
        let leafID = allocator.allocate(size: pageSize)
        var leaf = Data()
        leaf.appendBE(UInt32(0)) // nextId = 0 -> leaf node
        leaf.appendBE(UInt32(encodedRecords.count))
        for rec in encodedRecords {
            leaf.append(rec)
        }
        allocator.writeBlock(leafID, contents: leaf)
        rootNodeID = leafID
        treeHeight = 0
        nodeCount = 1
    } else {
        // Pack records into 4096-byte leaf pages with separator records promoted to a height-1 root.
        var leafPages: [[Data]] = []
        var separators: [Data] = []
        var current: [Data] = []
        var currentSize = 8

        for (idx, rec) in encodedRecords.enumerated() {
            guard 8 + rec.count <= pageSize else {
                die("single DS_Store record exceeds page size (\(rec.count) bytes)")
            }
            if !current.isEmpty && currentSize + rec.count > pageSize {
                if idx < encodedRecords.count - 1 {
                    leafPages.append(current)
                    separators.append(rec)
                    current = []
                    currentSize = 8
                } else if current.count >= 2 {
                    let sep = current.removeLast()
                    leafPages.append(current)
                    separators.append(sep)
                    current = [rec]
                    currentSize = 8 + rec.count
                } else if !leafPages.isEmpty && leafPages[leafPages.count - 1].count >= 2 {
                    // Rotate one record right across the previous separator to avoid an empty rightmost leaf.
                    let borrowed = leafPages[leafPages.count - 1].removeLast()
                    let prevSep = separators.removeLast()
                    separators.append(borrowed)
                    leafPages.append([prevSep])
                    separators.append(current[0])
                    current = [rec]
                    currentSize = 8 + rec.count
                } else {
                    die("cannot split \(encodedRecords.count) DS_Store records into non-empty B-tree pages")
                }
            } else {
                current.append(rec)
                currentSize += rec.count
            }
        }
        guard !current.isEmpty else {
            die("B-tree splitter produced empty rightmost leaf page")
        }
        leafPages.append(current)

        var leafIDs: [Int] = []
        for page in leafPages {
            let leafID = allocator.allocate(size: pageSize)
            var leaf = Data()
            leaf.appendBE(UInt32(0))
            leaf.appendBE(UInt32(page.count))
            for rec in page {
                leaf.append(rec)
            }
            allocator.writeBlock(leafID, contents: leaf)
            leafIDs.append(leafID)
        }

        let internalID = allocator.allocate(size: pageSize)
        var internalNode = Data()
        internalNode.appendBE(UInt32(leafIDs.last!)) // rightmost child
        internalNode.appendBE(UInt32(separators.count))
        for (idx, sep) in separators.enumerated() {
            internalNode.appendBE(UInt32(leafIDs[idx]))
            internalNode.append(sep)
        }
        guard internalNode.count <= pageSize else {
            die("internal B-tree root exceeds page size (\(internalNode.count) bytes)")
        }
        allocator.writeBlock(internalID, contents: internalNode)

        rootNodeID = internalID
        treeHeight = 1
        nodeCount = UInt32(leafIDs.count + 1)
    }

    var dsdb = Data()
    dsdb.appendBE(UInt32(rootNodeID))
    dsdb.appendBE(treeHeight)
    dsdb.appendBE(UInt32(sorted.count))
    dsdb.appendBE(nodeCount)
    dsdb.appendBE(UInt32(pageSize))
    allocator.writeBlock(dsdbSlot, contents: dsdb)

    let hintBlock = allocator.blocks[rootNodeID]
    let headerHint = hintBlock.address | hintBlock.order
    return allocator.encodeFile(tocName: "DSDB", tocBlockID: dsdbSlot, rootSlot: rootSlot, headerHint: headerHint)
}

// MARK: - Main

let config = parseArguments()

let fm = FileManager.default
var isDir: ObjCBool = false
guard fm.fileExists(atPath: config.mountPoint, isDirectory: &isDir), isDir.boolValue else {
    die("mount point directory not found: \(config.mountPoint)")
}

let bgURL = URL(fileURLWithPath: config.mountPoint).appendingPathComponent(config.backgroundRelativePath)
guard fm.fileExists(atPath: bgURL.path) else {
    die("background image not found: \(bgURL.path)")
}

let aliasData = buildAliasV2(
    mountPoint: config.mountPoint,
    volumeName: config.volumeName,
    relativePath: config.backgroundRelativePath
)

let bookmarkData: Data
do {
    bookmarkData = try bgURL.bookmarkData(
        options: [.minimalBookmark],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
    )
} catch {
    die("failed to create bookmark for '\(bgURL.path)': \(error.localizedDescription)")
}

let bwspDict: [String: Any] = [
    "ContainerShowSidebar": false,
    "ShowPathbar": false,
    "ShowSidebar": false,
    "ShowStatusBar": false,
    "ShowTabView": false,
    "ShowToolbar": false,
    "WindowBounds": config.windowBounds.finderString,
]

let icvpDict: [String: Any] = [
    "arrangeBy": "none",
    "backgroundColorBlue": 1.0,
    "backgroundColorGreen": 1.0,
    "backgroundColorRed": 1.0,
    "backgroundImageAlias": aliasData,
    "backgroundType": 2,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 100.0,
    "iconSize": config.iconSize,
    "labelOnBottom": true,
    "showIconPreview": true,
    "showItemInfo": false,
    "textSize": config.textSize,
    "viewOptionsVersion": 1,
]

let bwspPlist: Data
let icvpPlist: Data
do {
    bwspPlist = try PropertyListSerialization.data(fromPropertyList: bwspDict, format: .binary, options: 0)
    icvpPlist = try PropertyListSerialization.data(fromPropertyList: icvpDict, format: .binary, options: 0)
} catch {
    die("failed to serialize Finder plist records: \(error.localizedDescription)")
}

var records: [DSRecord] = [
    DSRecord(filename: ".", type: "bwsp", value: .blob(bwspPlist)),
    DSRecord(filename: ".", type: "icvp", value: .blob(icvpPlist)),
    DSRecord(filename: ".", type: "vSrn", value: .long(1)),
    DSRecord(filename: ".", type: "vstl", value: .fourCC("icnv")),
]

// Finder stores background image bookmarks in 1500-byte chunks: pBBk, pBB0, pBB1, ...
let bookmarkChunkSize = 1500
var offset = 0
var chunkIndex = 0
while offset < bookmarkData.count {
    let end = min(offset + bookmarkChunkSize, bookmarkData.count)
    let chunk = bookmarkData.subdata(in: offset..<end)
    let recordType: String
    if chunkIndex == 0 {
        recordType = "pBBk"
    } else {
        guard chunkIndex - 1 <= 9 else {
            die("bookmark data too large to encode in pBBk/pBB0..9 (\(bookmarkData.count) bytes)")
        }
        recordType = "pBB\(chunkIndex - 1)"
    }
    records.append(DSRecord(filename: ".", type: recordType, value: .blob(chunk)))
    offset = end
    chunkIndex += 1
}

for icon in config.icons {
    var iloc = Data(capacity: 16)
    iloc.appendBE(icon.x)
    iloc.appendBE(icon.y)
    iloc.appendBE(UInt32(0xFFFF_FFFF))
    iloc.appendBE(UInt32(0xFFFF_0000))
    records.append(DSRecord(filename: icon.name, type: "Iloc", value: .blob(iloc)))
}

let dsStoreData = buildDSStore(records: records)
let outputURL = URL(fileURLWithPath: config.outputPath)
do {
    try dsStoreData.write(to: outputURL, options: .atomic)
} catch {
    die("failed to write '\(outputURL.path)': \(error.localizedDescription)")
}

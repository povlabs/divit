import Foundation
import AppleArchive
import CryptoKit
import Security
import System

/// The locked notebooks of one backup and the password they are encrypted with. Each goes in as a file of its own in
/// `Sealed/`, named only by its ID. The encryption is Apple's (`AppleEncryptedArchive`, with scrypt for the password).
struct BackupSeal: Sendable {
    /// What a sealed backup is asked for with: the notebooks the index has as locked, and the saved password.
    struct Request: Sendable {
        var locked: Set<UUID>
        var password: String?
    }

    /// The password a restore opens sealed notebooks with. One typed in must fit; the saved one may be from another backup.
    enum Password: Sendable {
        case typed(String), saved(String)

        var text: String {
            switch self {
            case .typed(let text), .saved(let text): text
            }
        }
    }

    static let folder = "Sealed"
    static let fileExtension = "aea"

    let notebooks: Set<UUID>
    private let password: String

    /// Nil when none of `ids` is locked. Either the index or the notebook's own file saying so is enough.
    init?(_ request: Request, among ids: Set<UUID>, in root: StorageRoot) throws {
        notebooks = ids.filter { request.locked.contains($0) || Self.isLocked(NotebookPackage(root: root, id: $0)) }
        guard !notebooks.isEmpty else { return nil }
        guard let password = request.password, !password.isEmpty else { throw LibraryBackup.Failure.needsBackupPassword }
        self.password = password
    }

    /// Read straight from the manifest, or from the one before it when that is damaged.
    private static func isLocked(_ package: NotebookPackage) -> Bool {
        for file in [package.manifestURL, package.previousManifestURL] {
            guard let manifest = (try? Data(contentsOf: file)).flatMap({ try? JSONValue.parse($0) })?.objectValue else { continue }
            return ManifestCodec.decodeLibrary(manifest["library"]?.objectValue ?? [:]).isLocked
        }
        return false
    }

    static func file(_ id: UUID, in directory: URL) -> URL {
        directory.appending(path: folder, directoryHint: .isDirectory).appending(path: "\(id.uuidString).\(fileExtension)")
    }

    /// Apple's encryption refuses a password under 20 bytes, so it is given this digest, which is long enough for any.
    /// The same password typed on another keyboard has the same digest.
    private static func key(for password: String) -> String {
        SHA256.hash(data: Data(password.precomposedStringWithCompatibilityMapping.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Sealing

    /// Writes a notebook's package to `file`, encrypted.
    func seal(_ package: URL, to file: URL) throws {
        // Encoder first, file last. Any still open are closed on the way out.
        var streams: [() throws -> Void] = []
        defer { for close in streams { try? close() } }
        guard let keys = ArchiveHeader.FieldKeySet(LibraryBackup.fields),
              let disk = ArchiveByteStream.fileStream(path: FilePath(file.path(percentEncoded: false)), mode: .writeOnly, options: [.create, .truncate],
                                                      permissions: FilePermissions(rawValue: 0o644)) else { throw LibraryBackup.Failure.archive }
        streams.insert(disk.close, at: 0)
        let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__scrypt__none, compressionAlgorithm: .lz4)
        try context.setPassword(Self.key(for: password))
        guard let encrypt = ArchiveByteStream.encryptionStream(writingTo: disk, encryptionContext: context) else { throw LibraryBackup.Failure.archive }
        streams.insert(encrypt.close, at: 0)
        guard let encode = ArchiveStream.encodeStream(writingTo: encrypt) else { throw LibraryBackup.Failure.archive }
        streams.insert(encode.close, at: 0)
        try encode.writeDirectoryContents(archiveFrom: FilePath(package.path(percentEncoded: false)), keySet: keys, selectUsing: LibraryBackup.leavingOutCaches)
        while !streams.isEmpty { try streams.removeFirst()() }
    }

    // MARK: Opening

    struct Opened {
        /// Now in the unpacked backup's library, like any other notebook of it.
        var notebooks: Set<UUID> = []
        /// Left sealed, for want of their password.
        var waiting = 0
        var unreadable = 0
    }

    /// Opens the sealed notebooks of an unpacked backup into its library. A typed password that fits none of them is refused.
    static func open(in backup: StorageRoot, with password: Password?) throws -> Opened {
        let fileManager = FileManager.default
        let sealed = (try? fileManager.contentsOfDirectory(at: backup.url.appending(path: folder), includingPropertiesForKeys: nil)) ?? []
        let files = sealed.filter { $0.pathExtension == fileExtension && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
        guard !files.isEmpty else { return Opened() }
        guard let text = password?.text, files.contains(where: { fits(text, $0) }) else {
            if case .typed? = password { throw LibraryBackup.Failure.wrongBackupPassword }
            return Opened(waiting: files.count)
        }
        var opened = Opened()
        for file in files {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            let package = backup.package(id)
            do {
                try unseal(file, into: package, with: text)
                opened.notebooks.insert(id)
            } catch {
                let reason = LibraryBackup.Failure.explaining(error)
                if reason as? LibraryBackup.Failure == .noRoom { throw reason }
                // One damaged notebook is left out whole, and the rest still come.
                try? fileManager.removeItem(at: package)
                opened.unreadable += 1
            }
            try? fileManager.removeItem(at: file)
        }
        return opened
    }

    private static func fits(_ password: String, _ file: URL) -> Bool {
        (try? decrypting(file, with: password) { _ in true }) == true
    }

    private static func unseal(_ file: URL, into package: URL, with password: String) throws {
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let whole = try decrypting(file, with: password) { decrypted in
            guard let decode = ArchiveStream.decodeStream(readingFrom: decrypted) else { return false }
            defer { try? decode.close() }
            return try LibraryBackup.unpack(decode, to: package)
        }
        guard whole == true else { throw LibraryBackup.Failure.unreadable }
    }

    /// Hands `work` what `file` holds, or returns nil when the password doesn't open it.
    private static func decrypting<T>(_ file: URL, with password: String, _ work: (ArchiveByteStream) throws -> T) throws -> T? {
        guard let disk = ArchiveByteStream.fileStream(path: FilePath(file.path(percentEncoded: false)), mode: .readOnly, options: [],
                                                      permissions: FilePermissions(rawValue: 0o644)) else { throw LibraryBackup.Failure.unreadable }
        defer { try? disk.close() }
        guard let context = ArchiveEncryptionContext(from: disk) else { throw LibraryBackup.Failure.unreadable }
        try context.setPassword(key(for: password))
        // The password is checked as the stream opens.
        guard let decrypt = ArchiveByteStream.decryptionStream(readingFrom: disk, encryptionContext: context) else { return nil }
        defer { try? decrypt.close() }
        return try work(decrypt)
    }
}

/// Where the backup password is kept. Nil when none is set; setting nil removes it.
protocol BackupPasswordKeeping: Sendable {
    func password() -> String?
    func setPassword(_ password: String?) throws
}

/// In this device's Keychain: never synced, never in a backup, and readable once the device was unlocked after a restart.
struct KeychainBackupPassword: BackupPasswordKeeping {
    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.povlabs.divit.backup-password", kSecAttrAccount: "backup",
         kSecAttrSynchronizable: false, kSecUseDataProtectionKeychain: true]
    }

    func password() -> String? {
        var query = item, found: CFTypeRef?
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setPassword(_ password: String?) throws {
        guard let password, !password.isEmpty else {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.error(status) }
            return
        }
        let value: [CFString: Any] = [kSecValueData: Data(password.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Self.error(status) }
    }

    private static func error(_ status: OSStatus) -> NSError { NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
}

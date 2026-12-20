import Foundation

/// Dedicated `0600` local secrets file reader/writer (`~/.config/aeroclick/secrets.json`).
/// Prevents repeated macOS Keychain prompts after local ad-hoc/dev rebuilds while enforcing strict POSIX permissions.
enum SecretFileStore {
    static let defaultAccount = "GEMINI_API_KEY"
    private static let geminiAliases = ["GEMINI_API_KEY", "geminiApiKey"]

    static func read(
        account: String = defaultAccount,
        from url: URL,
        onInsecurePermissions: ((UInt16) -> Void)? = nil
    ) -> String? {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { return nil }

        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFREG
        else {
            return nil
        }

        let mode = UInt16(info.st_mode & 0o777)
        guard mode == 0o600 else {
            AeroLogger.tcc.warning(
                "Ignored secrets.json due to permissive POSIX mode=0o\(String(mode, radix: 8), privacy: .public) (expected 0o600)"
            )
            onInsecurePermissions?(mode)
            return nil
        }

        guard let data = try? handle.read(upToCount: 65537),
              data.count <= 65536,
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return nil
        }

        let candidateKeys = trimmedAccount == defaultAccount ? geminiAliases : [trimmedAccount]
        for key in candidateKeys {
            if let value = dict[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty,
               !value.hasPrefix("$")
            {
                return value
            }
        }
        return nil
    }

    /// Atomically writes a secret entry with strict `0600` POSIX permissions (never exposes a permissive temp file).
    static func write(_ value: String, account: String = defaultAccount, to url: URL) throws {
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAccount.isEmpty else { throw SecretStoreError.emptyAccount }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SecretStoreError.emptyValue }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temp = directory.appendingPathComponent("." + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlink(temp.path)
        }
        guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let payload = try JSONEncoder().encode([trimmedAccount: trimmed])
        try handle.write(contentsOf: payload)
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

typealias GeminiSecretFile = SecretFileStore

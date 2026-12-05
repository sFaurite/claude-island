//
//  ClaudeAccounts.swift
//  ClaudeIsland
//
//  Comptes Claude Code déclarés dans ~/.config/claude-comptes/comptes.json
//  (fichier écrit par ~/Outils/CLI/claudeComptes/comptes.py, lu aussi par le launcher).
//  Sans ce fichier : un seul compte, celui de ~/.claude, comme avant.
//

import CryptoKit
import Foundation

nonisolated struct ClaudeAccount: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    /// Initiale affichée devant les pastilles quand il y a plusieurs comptes.
    let short: String
    let configDir: URL
    /// Entrée du trousseau où Claude Code range le jeton OAuth de ce compte.
    let keychainService: String

    static let defaultConfigDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude")

    static let configFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claude-comptes/comptes.json")

    var isDefault: Bool { configDir.standardizedFileURL.path == Self.defaultConfigDir.standardizedFileURL.path }

    /// Cache de quota du compte. Pour le compte par défaut, c'est toujours
    /// ~/.claude/rate-limit-cache.json, que lisent aussi MonA et le launcher.
    var cacheURL: URL { configDir.appendingPathComponent("rate-limit-cache.json") }

    static let primary = ClaudeAccount(
        id: "cerema", label: "Cerema", short: "C",
        configDir: defaultConfigDir, keychainService: "Claude Code-credentials"
    )

    /// Comptes déclarés, dans l'ordre du fichier (le premier est le compte principal).
    /// Lu une fois au lancement : ajouter un compte demande de relancer l'app.
    static let all: [ClaudeAccount] = load()

    private static func load() -> [ClaudeAccount] {
        guard let data = try? Data(contentsOf: configFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["comptes"] as? [[String: Any]] else {
            return [primary]
        }
        let accounts = list.compactMap { entry -> ClaudeAccount? in
            guard let id = entry["id"] as? String else { return nil }
            let label = entry["libelle"] as? String ?? id
            let dir = expandTilde(entry["dossier"] as? String ?? "~/.claude")
            return ClaudeAccount(
                id: id,
                label: label,
                short: entry["court"] as? String ?? String(label.prefix(1)).uppercased(),
                configDir: dir,
                keychainService: entry["trousseau"] as? String ?? keychainService(for: dir)
            )
        }
        return accounts.isEmpty ? [primary] : accounts
    }

    /// `.claude.json` du compte : ~/.claude.json pour le dossier par défaut,
    /// sinon <dossier>/.claude.json (règle de Claude Code avec CLAUDE_CONFIG_DIR).
    var globalConfigURL: URL {
        isDefault
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
            : configDir.appendingPathComponent(".claude.json")
    }

    /// Identifiant du compte connecté (`oauthAccount.accountUuid`), celui que Claude Code
    /// écrit dans les lignes `session-owner` des transcriptions. nil tant que non connecté.
    func accountUuid() -> String? {
        guard let data = try? Data(contentsOf: globalConfigURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["oauthAccount"] as? [String: Any] else { return nil }
        return oauth["accountUuid"] as? String
    }

    /// accountUuid → id de compte, pour ventiler les statistiques.
    static func accountIdsByUuid() -> [String: String] {
        var map: [String: String] = [:]
        for account in all { if let uuid = account.accountUuid() { map[uuid] = account.id } }
        return map
    }

    /// Démo (quota factice) : relu à chaque relevé, pour que `comptes demo on|off`
    /// prenne effet sans relancer l'app.
    func isDemo() -> Bool {
        guard let data = try? Data(contentsOf: Self.configFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["comptes"] as? [[String: Any]],
              let entry = list.first(where: { ($0["id"] as? String) == id }) else {
            return false
        }
        return entry["demo"] as? Bool ?? false
    }

    /// Même calcul que Claude Code (2.1.333) : sans CLAUDE_CONFIG_DIR, « Claude Code-credentials » ;
    /// avec, suffixe des 8 premiers caractères hex du SHA-256 du chemin (NFC).
    static func keychainService(for dir: URL) -> String {
        if dir.standardizedFileURL.path == defaultConfigDir.standardizedFileURL.path {
            return "Claude Code-credentials"
        }
        let path = dir.path.precomposedStringWithCanonicalMapping
        let digest = SHA256.hash(data: Data(path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + hex.prefix(8)
    }

    private static func expandTilde(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}

/// Quota d'un compte, pour l'affichage.
struct AccountRateLimits: Identifiable, Equatable {
    let account: ClaudeAccount
    var data: RateLimitData?
    var id: String { account.id }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.account == rhs.account && lhs.data?.fetchedAt == rhs.data?.fetchedAt
            && lhs.data?.demo == rhs.data?.demo
    }
}

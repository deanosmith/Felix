import Foundation
import OSLog

struct TypingProfile: Codable, Equatable, Sendable {
    struct ReplacementRow {
        var shortcut: String
        var replacement: String
    }

    var fixesCapitals = true
    var fixesRepeatedLetters = true
    var fixesSpaces = true
    var replacements = ["thiis": "this", "thi s": "this"]

    static func load(from defaults: UserDefaults = .standard) -> TypingProfile {
        guard let data = defaults.data(forKey: "typingProfile") else { return TypingProfile() }
        do {
            var profile = try JSONDecoder().decode(TypingProfile.self, from: data)
            profile.replacements = try validatedReplacements(profile.replacementRows)
            return profile
        } catch {
            Logger(subsystem: "local.deanmsmith.Felix", category: "Correction")
                .error("Unable to load typing profile: \(error.localizedDescription, privacy: .public)")
            return TypingProfile()
        }
    }

    func save(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: "typingProfile")
    }

    var replacementRows: [ReplacementRow] {
        replacements.sorted { $0.key < $1.key }
            .map { ReplacementRow(shortcut: $0.key, replacement: $0.value) }
    }

    static func validatedReplacements(_ rows: [ReplacementRow]) throws -> [String: String] {
        var replacements: [String: String] = [:]
        for (index, row) in rows.enumerated() {
            let shortcut = row.shortcut.trimmingCharacters(in: .whitespaces)
            let replacement = row.replacement.trimmingCharacters(in: .whitespaces)
            let rowNumber = index + 1
            guard isValidPhrase(shortcut) else {
                throw ProfileError(row: rowNumber, message: "Enter one or two lowercase English words of up to 32 letters each in Shortcut.")
            }
            guard isValidPhrase(replacement) else {
                throw ProfileError(row: rowNumber, message: "Enter one or two lowercase English words of up to 32 letters each in Replacement.")
            }
            guard shortcut != replacement else {
                throw ProfileError(row: rowNumber, message: "Shortcut and replacement must differ.")
            }
            guard replacements[shortcut] == nil else {
                throw ProfileError(row: rowNumber, message: "This shortcut is already in the list.")
            }
            replacements[shortcut] = replacement
        }
        return replacements
    }

    private static func isValidPhrase(_ text: String) -> Bool {
        let words = text.components(separatedBy: " ")
        return (1...2).contains(words.count) && words.allSatisfy {
            (1...32).contains($0.count)
                && $0.unicodeScalars.allSatisfy { (97...122).contains($0.value) }
        }
    }

    struct ProfileError: LocalizedError {
        let row: Int
        let message: String

        var errorDescription: String? {
            "Row \(row): \(message)"
        }
    }
}

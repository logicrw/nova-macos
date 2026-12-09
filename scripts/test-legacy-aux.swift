import Foundation
var files: [String: Data] = ["aux.tsv": Data("我\tab\n".utf8), "README.md": Data("x".utf8)]
var m = "id: aux-x\ntype: aux\nname: X\nversion: 1.0.0\nfiles:\n  README.md: 11\n  aux.tsv: 22\n"
let changed = NovaPlugins.migrateLegacyAux(files: &files, manifestText: &m)
precondition(changed && files["codes.tsv"] != nil && files["aux.tsv"] == nil, "files migrated")
precondition(m.contains("  codes.tsv: 22") && !m.contains("aux.tsv"), "manifest migrated: \(m)")
var f2: [String: Data] = ["aux.tsv": Data()]; var m2 = "id: k\ntype: keymap\n"
precondition(!NovaPlugins.migrateLegacyAux(files: &f2, manifestText: &m2), "non-aux untouched")
print("PASS migrateLegacyAux")

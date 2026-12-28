import Foundation

/// Patches `extension.js` (the official Claude Code VS Code extension's
/// minified bundle) in three independent ways:
///
/// - **env**: makes storage helpers that read `process.env.CLAUDE_CONFIG_DIR`
///   directly see the value resolved from `claudeCode.environmentVariables`
///   instead. This is a from-scratch Swift port of the regex patterns and
///   pure string-transform logic originally published by Leo Giovanetti in
///   `leog/claude-code-config-dir-patcher-vscode` (MIT License) —
///   `patch-regexes.js` and `patch-core.js`. See ATTRIBUTIONS.md at the repo
///   root. Ported rather than vendored-and-run-via-JavaScriptCore so this
///   project never depends on that extension staying installed or being
///   updated promptly when Anthropic changes the minified bundle shape — we
///   can react ourselves, same day, instead of waiting.
/// - **ide**: a narrower, related fix for the IDE lock file path (same
///   upstream source).
/// - **clauderc**: our own addition, layered on the exact same spot "env"
///   already touches. Before falling back to `claudeCode.environmentVariables`
///   (global VS Code settings only — see `plans/specs/02` for why per-project
///   settings.json was deliberately dropped), it first looks for a `.clauderc`
///   at the open workspace folder (walking up directories, same as
///   `ClauderFile.find` on the Swift side) and uses its
///   `claudeCode.environmentVariables` block when present — same shape as the
///   setting, read directly off disk, no VS Code configuration API involved.
///   Because this builds on "env"'s existing propagation into
///   `process.env.CLAUDE_CONFIG_DIR`, every other internal reader already
///   benefits without being touched individually.
///
///   **Default-account fallback.** When no `.clauderc` is found at all
///   (walked up to the root, nothing), the helper now also reads our own
///   `accounts.json` (`~/Library/Application Support/ClaudeS/accounts.json`)
///   and resolves `defaultAccountSlug`'s `configDir`, returning it as the
///   `CLAUDE_CONFIG_DIR` env entry — same priority order `AccountResolver`
///   already uses on the Swift side (`.clauderc` → default account), now
///   actually enforced here too. This closes a real gap: without it, a
///   project with no `.clauderc` ran with `CLAUDE_CONFIG_DIR` simply unset,
///   which VS Code's keychain lookup treats as a *different* OAuth
///   credential slot than the one `cs`/this app always logs into (every
///   login here explicitly sets `CLAUDE_CONFIG_DIR`, even for the account
///   whose `configDir` happens to equal the native default) — so the
///   extension asked to log in again even though the right account was
///   already authenticated. A `.clauderc` that exists but has no valid
///   `claudeCode.environmentVariables` array still short-circuits to `null`
///   immediately (unchanged): that's an explicit "nothing project-specific
///   here" signal, not the same as "no `.clauderc` anywhere up the tree".
///
///   **One canonical implementation, migrated in place — never two.** The
///   injected helper keeps a single name, `__claudesResolveAccountEnv`,
///   across every revision of its body; there's no `V2`/`V3` sibling
///   function living alongside an older one. What tells an extension that
///   still carries a previous revision of the body apart from one already
///   current is a content fingerprint — a literal substring
///   (`clauderCurrentImplementationMarker`) only this revision's source
///   contains — checked in addition to the call-site regex
///   (`clauderCallSiteRegex`, which only tells us *a* version of the helper
///   is wired in, not which one). `Analysis.clauderNeedsMigration` is true
///   exactly when the call site is wired but the marker is missing;
///   `ClaudeExtensionJSPatchRunner` reacts to that by restoring the pristine
///   `.bak` and reapplying every sub-patch fresh from it — the old body is
///   fully replaced, not kept around, so at any point in time the installed
///   `extension.js` has at most one implementation of this helper, whichever
///   revision shipped with the `ClaudeS` build that last ran the patcher.
public enum ClaudeExtensionJSPatcher {
    public struct Analysis {
        public let envPatched: Bool
        public let envPatchable: Bool
        public let idePatched: Bool
        public let idePatchable: Bool
        /// True only when the call site is wired to our helper *and* the
        /// helper's body is the current revision (content fingerprint
        /// present) — see `clauderNeedsMigration` for "wired, but to an
        /// older body".
        public let clauderPatched: Bool
        public let clauderPatchable: Bool
        /// True when the call site is already wired to `__claudesResolveAccountEnv`
        /// but its body predates the current revision (content fingerprint
        /// missing). The needle `clauderNeedleRegex` no longer matches an
        /// already-patched file, so this can't be fixed in place — the
        /// caller needs to restore the pristine backup first, then reapply
        /// every sub-patch fresh. See the "One canonical implementation"
        /// note on the `ClaudeExtensionJSPatcher` doc.
        public let clauderNeedsMigration: Bool
    }

    public struct PatchResult {
        public let source: String
        public let changes: [String]
    }

    // MARK: - Regexes (ported from patch-regexes.js)
    //
    // The launch-env loop has three known minified shapes across Claude Code
    // versions (older to newer): a bare name/value copy, one that skips an
    // empty CLAUDE_CONFIG_DIR override, and one that also resolves a
    // process-wrapper-aware config dir after the loop. All three are matched
    // by making the relevant pieces optional.

    // Versions up to 2.1.281 or so return right after the optional
    // claudeProcessWrapper block; 2.1.358 inserts extra statements
    // (an `Object.assign`, a `BUN_ENABLE_CRASH_REPORTING` filter pass) before
    // the `return`. The lazy `.*?` absorbs whatever Anthropic puts there
    // without needing to enumerate it, as long as it's still the same
    // function (same `return \3.CLAUDE_CODE_ENTRYPOINT=` further down, same
    // envObjName backreference).
    private static let envNeedleRegex = try! NSRegularExpression(
        pattern:
            #"for\(let ([A-Za-z_$][\w$]*) of ([A-Za-z_$][\w$]*)\)\{?(?:if\((?:\1\.name==="CLAUDE_CONFIG_DIR"&&\1\.value===""|[A-Za-z_$][\w$]*\(\1\.name\))\)continue;)?if\(\1\.name\)([A-Za-z_$][\w$]*)\[\1\.name\]=\1\.value\|\|""[;}](?:let ([A-Za-z_$][\w$]*)=[A-Za-z_$][\w$]*\(\2,Boolean\([A-Za-z_$][\w$]*\("claudeProcessWrapper"\)\)\);if\(\4!==void 0\)\3\.CLAUDE_CONFIG_DIR=\4;)?.*?return \3\.CLAUDE_CODE_ENTRYPOINT="#
    )

    private static let envPatchedRegex = try! NSRegularExpression(
        pattern:
            #"if\(([A-Za-z_$][\w$]*)\.CLAUDE_CONFIG_DIR\)process\.env\.CLAUDE_CONFIG_DIR=\1\.CLAUDE_CONFIG_DIR;for\(let ([A-Za-z_$][\w$]*) of ([A-Za-z_$][\w$]*)\)\{?(?:if\((?:\2\.name==="CLAUDE_CONFIG_DIR"&&\2\.value===""|[A-Za-z_$][\w$]*\(\2\.name\))\)continue;)?if\(\2\.name\)\1\[\2\.name\]=\2\.value\|\|""[;}](?:let ([A-Za-z_$][\w$]*)=[A-Za-z_$][\w$]*\(\3,Boolean\([A-Za-z_$][\w$]*\("claudeProcessWrapper"\)\)\);if\(\4!==void 0\)\1\.CLAUDE_CONFIG_DIR=\4;)?.*?return \1\.CLAUDE_CODE_ENTRYPOINT="#
    )

    private static let ideNeedleRegex = try! NSRegularExpression(
        pattern: #"let ([A-Za-z_$][\w$]*)=([A-Za-z_$][\w$]*)\.join\(([A-Za-z_$][\w$]*)\.homedir\(\),"\.claude","ide"\);return"#
    )

    private static let idePatchedRegex = try! NSRegularExpression(
        pattern:
            #"let ([A-Za-z_$][\w$]*)=([A-Za-z_$][\w$]*)\.join\(process\.env\.CLAUDE_CONFIG_DIR\|\|\2\.join\(([A-Za-z_$][\w$]*)\.homedir\(\),"\.claude"\),"ide"\);return"#
    )

    // `.clauderc` needle: the function that builds the env object `claude`
    // processes get launched with — `let J=<readSetting>(<getConfig>("environmentVariables")),Q=<envExpr>;`.
    // `envExpr` is either the inline `{...process.env}` (older builds) or a
    // zero-arg call to a helper that does the same clone plus its own
    // deletions, e.g. `_Ct()` (2.1.358+) — captured as group 7 and reused
    // verbatim by `patchClauderc` so we never drop whatever Anthropic's own
    // helper does. Unaffected by whether "env" above has been applied: that
    // patch only touches the for-loop further down, never this line.
    private static let clauderNeedleRegex = try! NSRegularExpression(
        pattern:
            #"function ([A-Za-z_$][\w$]*)\(([A-Za-z_$][\w$]*)\)\{let ([A-Za-z_$][\w$]*)=([A-Za-z_$][\w$]*)\(([A-Za-z_$][\w$]*)\("environmentVariables"\)\),([A-Za-z_$][\w$]*)=(\{\.\.\.process\.env\}|[A-Za-z_$][\w$]*\(\));"#
    )

    /// Tells us *a* revision of the helper is wired in — doesn't say which.
    /// Same function name across every revision on purpose (see the
    /// "One canonical implementation" doc note); combine with
    /// `clauderCurrentImplementationMarker` to know whether it's current.
    private static let clauderCallSiteRegex = try! NSRegularExpression(
        pattern:
            #"let [A-Za-z_$][\w$]*=__claudesResolveAccountEnv\(\)\?\?[A-Za-z_$][\w$]*\([A-Za-z_$][\w$]*\("environmentVariables"\)\)"#
    )

    /// A literal substring that only exists in the current revision of
    /// `clauderHelperFunctionSource` (the default-account fallback reading
    /// `accounts.json`). Plain substring search, not a regex — it's a
    /// version fingerprint, not a pattern to extract anything from.
    private static let clauderCurrentImplementationMarker = "\"ClaudeS\",\"accounts.json\""

    // MARK: - Pure analysis/transform (ported from patch-core.js, plus our own "clauderc")

    public static func analyze(_ source: String) -> Analysis {
        let range = NSRange(source.startIndex..., in: source)
        let clauderWired = clauderCallSiteRegex.firstMatch(in: source, range: range) != nil
        let clauderCurrent = clauderWired && source.contains(clauderCurrentImplementationMarker)
        return Analysis(
            envPatched: envPatchedRegex.firstMatch(in: source, range: range) != nil,
            envPatchable: envNeedleRegex.firstMatch(in: source, range: range) != nil,
            idePatched: idePatchedRegex.firstMatch(in: source, range: range) != nil,
            idePatchable: ideNeedleRegex.firstMatch(in: source, range: range) != nil,
            clauderPatched: clauderCurrent,
            clauderPatchable: clauderNeedleRegex.firstMatch(in: source, range: range) != nil,
            clauderNeedsMigration: clauderWired && !clauderCurrent
        )
    }

    public static func applyPatch(_ source: String) -> PatchResult {
        let status = analyze(source)
        var next = source
        var changes: [String] = []

        if !status.envPatched, status.envPatchable {
            next = patchEnv(next)
            changes.append("env")
        }
        // Newer builds route the IDE lock path through a CLAUDE_CONFIG_DIR-aware
        // helper, so the hardcoded needle is legitimately absent — only patch
        // when the unpatched form is actually present.
        if !status.idePatched, status.idePatchable {
            next = patchIdePath(next)
            changes.append("ide")
        }
        if !status.clauderPatched, status.clauderPatchable {
            next = patchClauderc(next)
            changes.append("clauderc")
        }

        return PatchResult(source: next, changes: changes)
    }

    private static func patchEnv(_ source: String) -> String {
        let range = NSRange(source.startIndex..., in: source)
        guard let match = envNeedleRegex.firstMatch(in: source, range: range),
              let fullRange = Range(match.range, in: source),
              let envObjName = group(match, 3, in: source)
        else { return source }

        let prelude = "if(\(envObjName).CLAUDE_CONFIG_DIR)process.env.CLAUDE_CONFIG_DIR=\(envObjName).CLAUDE_CONFIG_DIR;"
        return source.replacingCharacters(in: fullRange, with: prelude + source[fullRange])
    }

    private static func patchIdePath(_ source: String) -> String {
        let range = NSRange(source.startIndex..., in: source)
        guard let match = ideNeedleRegex.firstMatch(in: source, range: range),
              let fullRange = Range(match.range, in: source),
              let varName = group(match, 1, in: source),
              let pathModuleName = group(match, 2, in: source),
              let osModuleName = group(match, 3, in: source)
        else { return source }

        let replacement =
            "let \(varName)=\(pathModuleName).join(process.env.CLAUDE_CONFIG_DIR||" +
            "\(pathModuleName).join(\(osModuleName).homedir(),\".claude\"),\"ide\");return"
        return source.replacingCharacters(in: fullRange, with: replacement)
    }

    /// Walks up from the open workspace folder looking for `.clauderc`
    /// (`fs`/`path` sync calls — same cost shape as `ClauderFile.find` on the
    /// Swift side; `Q9`-equivalent callers are few and never hot-path). Reads
    /// its `claudeCode.environmentVariables` block directly, same shape the
    /// setting itself uses, so nothing downstream needs to know this file
    /// exists. A `.clauderc` that's found but malformed/missing the array
    /// short-circuits to `null` right there (explicit "nothing here" signal,
    /// doesn't keep walking up nor fall through to the default account).
    ///
    /// Only when no `.clauderc` exists anywhere up to the root does it fall
    /// back to this app's own `accounts.json`, resolving `defaultAccountSlug`
    /// the same way `AccountResolver`/`AccountsConfig.defaultAccount` do on
    /// the Swift side, and returning that account's `CLAUDE_CONFIG_DIR` —
    /// same shape as a `.clauderc` entry, so the "env" patch propagates it
    /// into `process.env.CLAUDE_CONFIG_DIR` exactly the same way. Any failure
    /// anywhere (no `accounts.json`, malformed JSON, no default set, no
    /// workspace folder open) falls through to `null`, meaning "use VS
    /// Code's global setting/plain environment like before" — this patch is
    /// additive, never a hard failure.
    private static let clauderHelperFunctionSource = """
    function __claudesResolveAccountEnv(){try{var cfs=require("fs"),cpath=require("path"),cvscode=require("vscode");\
    var cfolders=cvscode.workspace.workspaceFolders;if(cfolders&&cfolders.length){\
    var cdir=cfolders[0].uri.fsPath;while(true){var ccand=cpath.join(cdir,".clauderc");\
    if(cfs.existsSync(ccand)){var cparsed=JSON.parse(cfs.readFileSync(ccand,"utf8"));\
    var carr=cparsed["claudeCode.environmentVariables"];return Array.isArray(carr)?carr:null}\
    var cparent=cpath.dirname(cdir);if(cparent===cdir)break;cdir=cparent}}\
    var cos=require("os");\
    var cacc=cpath.join(cos.homedir(),"Library","Application Support","ClaudeS","accounts.json");\
    if(!cfs.existsSync(cacc))return null;\
    var cdata=JSON.parse(cfs.readFileSync(cacc,"utf8"));var cslug=cdata.defaultAccountSlug;if(!cslug)return null;\
    var cdef=(cdata.accounts||[]).find(function(a){return a&&a.slug===cslug});\
    if(!cdef||!cdef.configDir)return null;var craw=String(cdef.configDir);\
    var cexp=craw==="~"||craw.indexOf("~/")===0?cos.homedir()+craw.slice(1):craw;\
    return[{name:"CLAUDE_CONFIG_DIR",value:cexp}]}catch(ce){return null}}
    """

    private static func patchClauderc(_ source: String) -> String {
        let range = NSRange(source.startIndex..., in: source)
        guard let match = clauderNeedleRegex.firstMatch(in: source, range: range),
              let fullRange = Range(match.range, in: source),
              let funcName = group(match, 1, in: source),
              let param = group(match, 2, in: source),
              let jVar = group(match, 3, in: source),
              let readSetting = group(match, 4, in: source),
              let getConfig = group(match, 5, in: source),
              let qVar = group(match, 6, in: source),
              let envExpr = group(match, 7, in: source)
        else { return source }

        let replacement =
            clauderHelperFunctionSource +
            "function \(funcName)(\(param)){let \(jVar)=__claudesResolveAccountEnv()??" +
            "\(readSetting)(\(getConfig)(\"environmentVariables\")),\(qVar)=\(envExpr);"
        return source.replacingCharacters(in: fullRange, with: replacement)
    }

    private static func group(_ match: NSTextCheckingResult, _ index: Int, in source: String) -> String? {
        guard index < match.numberOfRanges, let range = Range(match.range(at: index), in: source) else {
            return nil
        }
        return String(source[range])
    }
}

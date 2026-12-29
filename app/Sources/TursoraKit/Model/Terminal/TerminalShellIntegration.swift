import Foundation

/// Shell-side scripts for the two directions of terminal ↔ browser folder sync.
///
/// Nothing here is ever typed into a running shell and no user startup file is
/// modified: zsh reads a temporary `ZDOTDIR`, bash a temporary `--rcfile` and
/// fish an `--init-command`, and each of those loads the user's own files the
/// way that shell normally would. Navigation paths never enter executable shell
/// text — only a generated directory name and a hex token do; a requested path
/// is read as data from the private request file, and a reported path leaves
/// the shell percent-encoded inside an OSC 7 sequence.
enum TerminalShellIntegration {
    /// Shells with a folder integration. Detection uses the executable name,
    /// the way login shells are configured, so a copy in another directory
    /// still matches; macOS `/bin/sh` stays unintegrated even though it is bash.
    enum Kind: String, Equatable, CaseIterable {
        case zsh, bash, fish

        /// Only zsh can act on a request while the user is sitting at an idle
        /// prompt; bash and fish apply it when the next prompt is drawn.
        var appliesRequestsWhileIdle: Bool { self == .zsh }
    }

    static func kind(forShell path: String) -> Kind? {
        Kind(rawValue: URL(fileURLWithPath: path).lastPathComponent)
    }

    /// Interactive arguments for a shell without an integration.
    static let plainArguments = ["-il"]

    /// What a shell is started with to keep its folder and the browser's in step.
    struct Setup {
        /// Interactive arguments the shell needs to load its integration.
        let arguments: [String]
        let environment: [String: String]
        /// Contents by name, for the private directory the request file is in.
        var files: [String: String] = [:]
    }

    static func setup(_ kind: Kind, directory: URL, token: String, environment: [String: String]) -> Setup {
        switch kind {
        case .zsh:
            var values = environment
            values["TURSORA_USER_ZDOTDIR_SET"] = environment["ZDOTDIR"] == nil ? "0" : "1"
            values["TURSORA_USER_ZDOTDIR"] = environment["ZDOTDIR"] ?? ""
            values["ZDOTDIR"] = directory.path
            return Setup(arguments: plainArguments, environment: values,
                         files: [".zshenv": zshStartup, "integration.zsh": zshIntegration(directory: directory, token: token)])
        case .bash:
            // bash reads --rcfile only for a non-login interactive shell; the
            // generated file replays the login startup files itself. bash also
            // stops looking for long options at the first short one, so
            // --rcfile has to come before -i.
            return Setup(arguments: ["--rcfile", directory.appendingPathComponent("bashrc").path, "-i"], environment: environment,
                         files: ["bashrc": bashRunCommands(directory: directory, token: token)])
        case .fish:
            return Setup(arguments: ["--init-command", fishInitCommand(directory: directory, token: token), "-il"],
                         environment: environment)
        }
    }

    /// Only a generated directory name and a hex token enter executable shell
    /// text; navigation paths are read literally from the private request file.
    private static func script(_ text: String, directory: URL, token: String) -> String {
        let root = "'" + directory.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return text.replacingOccurrences(of: "TOKEN", with: token).replacingOccurrences(of: "ROOT", with: root)
    }

    // MARK: - zsh

    /// The one wrapper restores the real ZDOTDIR before sourcing .zshenv.
    /// Native zsh then reads .zprofile/.zshrc/.zlogin/.zlogout normally, including
    /// any ZDOTDIR or RCS changes made by the user's own startup files.
    private static let zshStartup = #"""
    builtin typeset _tursora_integration_file="$ZDOTDIR/integration.zsh"
    if [[ "$TURSORA_USER_ZDOTDIR_SET" == 1 ]]; then
      builtin export ZDOTDIR="$TURSORA_USER_ZDOTDIR"
    else
      builtin unset ZDOTDIR
    fi
    builtin unset TURSORA_USER_ZDOTDIR_SET TURSORA_USER_ZDOTDIR
    if [[ -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then
      builtin source "${ZDOTDIR-$HOME}/.zshenv"
    fi
    if [[ -o interactive ]]; then
      builtin source "$_tursora_integration_file"
    fi
    builtin unset _tursora_integration_file
    """#

    /// Waits for requests in the line editor, and reports `$PWD` as OSC 7 from
    /// the precmd hook, so the browser can follow a shell-side `cd` without the
    /// user installing anything. There `NO_MULTIBYTE` makes the loop byte-wise, so
    /// a non-ASCII path is percent-encoded as its UTF-8 octets rather than as
    /// code points.
    static func zshIntegration(directory: URL, token: String) -> String {
        script(#"""
        function _ts_TOKEN_report() {
          builtin emulate -L zsh
          builtin local number="$1" result="$2" responsefd
          [[ -d ROOT ]] || return 1
          builtin sysopen -w -o creat,trunc,cloexec,nofollow -m 600 -u responsefd ROOT/response.next || return 1
          builtin syswrite -o "$responsefd" 'TOKEN'$'\0'"$number"$'\0'"$result"$'\0'"$PWD"$'\0'
          builtin exec {responsefd}>&-
          builtin zf_mv -f -- ROOT/response.next ROOT/response
        }
        # Goes to folder $1, and changes nothing if the shell is in it: a cd
        # to the same path would overwrite OLDPWD.
        function _ts_TOKEN_enter() {
          builtin emulate -L zsh
          [[ "$PWD" == "$1" ]] || { builtin cd -- "$1" 2>/dev/null; return }
          [[ . -ef "$1" ]] && return 0
          # Another folder has taken the place of the one the shell is in. Only
          # cd itself sets where cd - goes, so it is set by going there.
          builtin local previous="$OLDPWD"
          builtin cd -- "$1" 2>/dev/null || return 1
          builtin cd -q -- "$previous" 2>/dev/null || return 0
          builtin cd -q -- "$1" 2>/dev/null
        }
        function _ts_TOKEN_apply() {
          builtin emulate -L zsh
          builtin local number target
          if [[ -r ROOT/request ]]; then
            { IFS= builtin read -r -d '' number && IFS= builtin read -r -d '' target } < ROOT/request || return 1
            [[ "$number" == <-> && "$target" == /* ]] || return 1
            if [[ "$number" != "$_ts_TOKEN_last" ]]; then
              if _ts_TOKEN_enter "$target"; then
                _ts_TOKEN_last="$number"
                _ts_TOKEN_report "$number" ok
                return 0
              else
                _ts_TOKEN_report "$number" failed
                return 1
              fi
            fi
          fi
          _ts_TOKEN_report "${_ts_TOKEN_last:-0}" ok
        }
        function _ts_TOKEN_wake() {
          builtin emulate -L zsh
          builtin local bytes
          # Drain once (bounded 8192 bytes); ZLE calls again if more remain.
          builtin sysread -i "$_ts_TOKEN_fd" -t 0 bytes 2>/dev/null || return 0
          [[ "$CONTEXT" == start && -z "$BUFFER" ]] || return 0
          _ts_TOKEN_apply
          builtin zle reset-prompt
        }
        function _ts_TOKEN_prompt() {
          builtin emulate -L zsh
          [[ -d ROOT ]] || return 0
          if [[ -z "$_ts_TOKEN_fd" ]]; then
            builtin zmodload zsh/system || return 0
            # Load only prefixed names; never replace the user's mv command.
            builtin zmodload -F zsh/files b:zf_mv || return 0
            builtin typeset -g _ts_TOKEN_fd
            builtin sysopen -rw -o cloexec,nonblock -u _ts_TOKEN_fd ROOT/wake || return 0
            builtin zle -N _ts_TOKEN_wake
            builtin zle -F -w "$_ts_TOKEN_fd" _ts_TOKEN_wake
          fi
          _ts_TOKEN_apply
          _ts_TOKEN_osc7
          return 0
        }
        builtin typeset -ga precmd_functions
        precmd_functions+=(_ts_TOKEN_prompt)
        function _ts_TOKEN_osc7() {
          builtin emulate -L zsh -o no_multibyte
          builtin local location="$PWD" encoded="" char hex
          builtin local -i index
          for (( index = 1; index <= ${#location}; index++ )); do
            char="${location[index]}"
            if [[ "$char" == [A-Za-z0-9/._-] ]]; then
              encoded+="$char"
            else
              builtin printf -v hex '%%%02X' "'$char"
              encoded+="$hex"
            fi
          done
          builtin print -rn -- $'\e]7;file://'"${HOST}${encoded}"$'\a'
        }

        """#, directory: directory, token: token)
    }

    // MARK: - bash

    /// bash ignores `--rcfile` for a login shell, so the session is started as
    /// an interactive non-login shell and this file reads the same startup
    /// files a login bash would, in the same order, before adding the hook.
    /// `PROMPT_COMMAND` keeps whatever the user's files installed.
    static func bashRunCommands(directory: URL, token: String) -> String {
        script(#"""
        # Tursora folder integration. This file stands in for the personal
        # startup file of this one shell; the user's own files are read first
        # and are never modified.
        if [ -r /etc/profile ]; then . /etc/profile; fi
        for _ts_TOKEN_startup in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile" "$HOME/.bashrc"; do
          if [ -r "$_ts_TOKEN_startup" ]; then . "$_ts_TOKEN_startup"; break; fi
        done
        unset _ts_TOKEN_startup
        # Byte-wise percent encoding: LC_ALL=C makes ${#s} and ${s:i:1} count
        # octets, so a UTF-8 path encodes the way a file URL expects. bash 3.2
        # sign-extends an octet above 7F, so only the last two digits count.
        _ts_TOKEN_osc7() {
          local LC_ALL=C
          local location="$PWD" encoded="" char hex index
          for (( index = 0; index < ${#location}; index++ )); do
            char="${location:index:1}"
            case "$char" in
              [A-Za-z0-9/._-]) encoded="$encoded$char" ;;
              *) printf -v hex '%02X' "'$char"; encoded="$encoded%${hex: -2}" ;;
            esac
          done
          printf '\033]7;file://%s%s\a' "$HOSTNAME" "$encoded"
        }
        # The request is data: it is read NUL-delimited, never run as a command.
        # A request is consumed only once it has been applied, so a manual cd
        # afterwards is not undone at the next prompt. The user's files may have
        # set nounset, so a variable that can be unset is read with a default.
        _ts_TOKEN_apply() {
          local number target
          [ -r ROOT/request ] || return 0
          { IFS= read -r -d '' number && IFS= read -r -d '' target; } < ROOT/request || return 0
          case "$number" in ''|*[!0-9]*) return 0 ;; esac
          case "$target" in /*) ;; *) return 0 ;; esac
          [ "$number" = "${_ts_TOKEN_last:-}" ] && return 0
          if [ "$PWD" != "$target" ]; then
            builtin cd -- "$target" 2>/dev/null || return 0
          elif ! [ . -ef "$target" ]; then
            # Another folder has taken the place of the one the shell is in.
            # The cd makes OLDPWD this same path, so it is put back.
            local previous="${OLDPWD:-}"
            builtin cd -- "$target" 2>/dev/null || return 0
            [ -z "$previous" ] || OLDPWD="$previous"
          fi
          _ts_TOKEN_last="$number"
        }
        _ts_TOKEN_prompt() {
          local _ts_TOKEN_status=$?
          _ts_TOKEN_apply
          _ts_TOKEN_osc7
          return $_ts_TOKEN_status
        }
        if [ -n "${PROMPT_COMMAND:-}" ]; then
          PROMPT_COMMAND="$PROMPT_COMMAND"$'\n'"_ts_TOKEN_prompt"
        else
          PROMPT_COMMAND="_ts_TOKEN_prompt"
        fi
        """#, directory: directory, token: token)
    }

    // MARK: - fish

    /// fish evaluates `--init-command` after its own configuration, so the
    /// user's `config.fish` is untouched and still wins for everything else.
    /// `string escape --style=url` escapes the separators too; the replacement
    /// puts them back so the result stays an absolute file URL path.
    static func fishInitCommand(directory: URL, token: String) -> String {
        script(#"""
        function _ts_TOKEN_osc7 --on-variable PWD
            set -l encoded (string replace --all --regex -- '%2[Ff]' / (string escape --style=url -- $PWD))
            printf '\033]7;file://%s%s\a' "$hostname" "$encoded"
        end
        function _ts_TOKEN_prompt --on-event fish_prompt
            _ts_TOKEN_apply
            # The PWD hook stays silent when a request lands on the folder the
            # shell is already in, so every prompt reports as well.
            _ts_TOKEN_osc7
        end
        function _ts_TOKEN_apply
            if not test -r ROOT/request
                return 0
            end
            begin
                read --null --local number
                or return 0
                read --null --local target
                or return 0
                if not string match --quiet --regex -- '^[0-9]+$' "$number"
                    return 0
                end
                if not string match --quiet -- '/*' "$target"
                    return 0
                end
                if test "$number" = "$_ts_TOKEN_last"
                    return 0
                end
                if builtin cd "$target" 2>/dev/null
                    set -g _ts_TOKEN_last "$number"
                end
            end < ROOT/request
            return 0
        end
        _ts_TOKEN_osc7
        """#, directory: directory, token: token)
    }
}

# lib/kiyo-json.sh — JSON helpers for the tools' --json output (jphein/kiyo-xhci-fix#20). Sourced, not run.
# json_str <text>: a JSON string literal. Escapes the backslash, the quote and EVERY control character U+0001-U+001F
# (\n \r \t by name, the rest as \u00XX); bytes from 0x80 up pass through, so UTF-8 stays UTF-8. (A bash string
# cannot hold U+0000.) xreview r1 on #38: escaping only \ " \t \n \r let \001 or a form feed break the document.
json_str() {
    local LC_ALL=C s=$1 out="" c i
    for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        case $c in
            '\') out+='\\' ;;
            '"') out+='\"' ;;
            $'\n') out+='\n' ;;
            $'\r') out+='\r' ;;
            $'\t') out+='\t' ;;
            [$'\001'-$'\037']) printf -v c '\\u%04x' "'$c"; out+=$c ;;
            *) out+=$c ;;
        esac
    done
    printf '"%s"' "$out"
}
# json_error <tool> <message>: the one document a --json run prints when it stops before its own output
json_error() { printf '{"tool":%s,"error":%s}\n' "$(json_str "$1")" "$(json_str "$2")"; }

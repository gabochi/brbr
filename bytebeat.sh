#!/bin/bash
# bytebeat.sh — Bytebeat RPN en bash puro + aplay
# Números en hex (ff=255, a=10). REPL con readline (historia, edición).

# Auto-rlwrap: historial persistente con flechas arriba/abajo
if [[ -t 0 && -z $RWRAPPED ]] && command -v rlwrap >/dev/null; then
    export RWRAPPED=1
    exec rlwrap -H "$HOME/.bytebeat_history" "$0" "$@"
fi

RATE=8000
CHUNK=512

rpn_compile() {
    local -a s=()
    local tok a b
    local -a tokens
    set -f; tokens=($1); set +f
    for tok in "${tokens[@]}"; do
        case $tok in
            dup)    ((${#s[@]})) && s+=("${s[-1]}");;
            swap)   if ((${#s[@]}>=2)); then
                        a="${s[-1]}"; unset 's[-1]'
                        b="${s[-1]}"; unset 's[-1]'
                        s+=("$a"); s+=("$b")
                    fi;;
            over)   if ((${#s[@]}>=2)); then
                        a="${s[-2]}"; s+=("$a")
                    fi;;
            drop)   ((${#s[@]})) && unset 's[-1]';;
            clr|clear) s=();;
            t|s)    s+=("$tok");;
            '~')    ((${#s[@]})) && { a="${s[-1]}"; unset 's[-1]'; s+=("(~$a)"); };;
            '+'|'-'|'*'|'/'|'%'|'&'|'|'|'^'|'<<'|'>>')
                    if ((${#s[@]}>=2)); then
                        b="${s[-1]}"; unset 's[-1]'
                        a="${s[-1]}"; unset 's[-1]'
                        s+=("($a$tok$b)")
                    else
                        echo "stk underflow: $tok" >&2
                    fi;;
            [0-9a-fA-F]*)
                    if [[ $tok =~ ^[0-9a-fA-F]+$ ]]; then
                        s+=("16#$tok")
                    else
                        echo "? $tok" >&2
                    fi;;
            *)      echo "? $tok" >&2;;
        esac
    done
    if ((${#s[@]})); then echo "${s[-1]}"; else echo "t"; fi
}

# --- Archivos compartidos para IPC ---
expr_file=$(mktemp /tmp/bytebeat_expr.XXXXXX)
t_file=$(mktemp /tmp/bytebeat_t.XXXXXX)
echo 't' > "$expr_file"
echo '0' > "$t_file"

# --- Pipeline de audio: generador → aplay (se mata y recrea en cada cambio) ---
generator() {
    local t=0 expr buf v byte
    IFS= read -r t < "$t_file" 2>/dev/null || t=0
    while true; do
        IFS= read -r expr < "$expr_file" || expr='t'
        buf=''
        for ((i=0; i<CHUNK; i++)); do
            v=0; v=$(( expr )) 2>/dev/null || v=0
            printf -v byte '\\x%02x' "$(( v & 255 ))"
            buf+=$byte
            ((t++))
        done
        printf '%b' "$buf"
        printf '%s\n' "$t" > "${t_file}.tmp" && mv "${t_file}.tmp" "$t_file"
    done
}

start_audio() {
    audio_fifo=$(mktemp -u /tmp/bytebeat_fifo.XXXXXX)
    mkfifo "$audio_fifo"
    # buffer-size=128 = 16ms — mínimo delay perceptible
    aplay -f U8 -r $RATE -c 1 --buffer-size=128 < "$audio_fifo" 2>/dev/null &
    APLAY_PID=$!
    generator > "$audio_fifo" 2>/dev/null &
    GEN_PID=$!
}

stop_audio() {
    [[ -z $GEN_PID && -z $APLAY_PID ]] && return
    kill "$GEN_PID" 2>/dev/null; wait "$GEN_PID" 2>/dev/null
    # aplay recibe EOF al cerrarse el FIFO; esperar hasta 1 s y forzar
    local end=$(( SECONDS + 1 ))
    while (( SECONDS < end )) && kill -0 "$APLAY_PID" 2>/dev/null; do :; done
    kill "$APLAY_PID" 2>/dev/null; wait "$APLAY_PID" 2>/dev/null
    rm -f "$audio_fifo"
    APLAY_PID=''; GEN_PID=''
}

cleanup() {
    stop_audio
    rm -f "$expr_file" "$t_file" "${expr_file}.tmp" "${t_file}.tmp"
    exit 0
}
trap cleanup INT TERM EXIT

command -v aplay >/dev/null || { echo "ERROR: aplay no encontrado" >&2; exit 1; }

start_audio

echo "bytebeat RPN — ${RATE}Hz U8 mono" >&2
echo "  numeros en hex (ff=255, a=10)" >&2
echo '  s: stack  =: ev  q: quit  .: expr' >&2

[[ -z $RWRAPPED ]] && read_opts='-e' || read_opts=''
while IFS= read $read_opts -p '> ' line; do
    case $line in
        q|Q) break;;
        =|eval)
            IFS= read -r t < "$t_file"
            IFS= read -r expr < "$expr_file"
            printf 't=%#x  out=%#x (%d)\n' "$t" "$(( expr & 255 ))" "$(( expr & 255 ))" >&2
            ;;
        .|p) IFS= read -r expr < "$expr_file"; echo "$expr" >&2;;
        s|stack|f)
            IFS= read -r t < "$t_file"
            IFS= read -r expr < "$expr_file"
            echo "expr: $expr" >&2
            printf 't = %#x (%d)\n' "$t" "$t" >&2
            printf 'out= %#x (%d)\n' "$(( expr & 255 ))" "$(( expr & 255 ))" >&2
            ;;
        '' ) ;;
        *)
            expr=$(rpn_compile "$line")
            stop_audio
            printf '%s\n' "$expr" > "${expr_file}.tmp" && mv "${expr_file}.tmp" "$expr_file"
            start_audio
            echo "=> $expr" >&2
            ;;
    esac
done

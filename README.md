# bytebeat.sh

Bytebeat en **bash puro** + `aplay`. REPL con readline, historial persistente,
números en hex, y actualización de audio instantánea.

## Requisitos

- **bash** ≥ 4.0
- **aplay** (parte de `alsa-utils`)
- **rlwrap** (opcional, para historial persistente)

```bash
# Debian/Ubuntu
sudo apt install alsa-utils rlwrap

# Arch
sudo pacman -S alsa-utils rlwrap
```

## Uso

```bash
./bytebeat.sh
```

Comandos del REPL:

| Entrada | Descripción |
|---------|-------------|
| `t 32 >>` | Expresión bytebeat (RPN, números en hex) |
| `s`       | Muestra expresión, `t` y `out` actuales |
| `=`       | Evalúa y muestra `t` y `out` |
| `.`       | Muestra la expresión actual |
| `q`       | Salir |

## Arquitectura

```mermaid
flowchart TB
    subgraph Terminal
        USER[Usuario]
    end

    subgraph "bytebeat.sh (PID $$)"
        REPL["REPL<br/>(read -e / rlwrap)<br/>while read line"]
        RPN["rpn_compile()<br/>RPN → bash arithmetic"]
        MAIN["start_audio() / stop_audio()"]
    end

    subgraph "Procesos de audio"
        GEN["generator()<br/>(subshell, PID $GEN_PID)<br/>lee expr_file,<br/>evalúa $(( expr )),<br/>escribe bytes al FIFO"]
        AP["aplay<br/>(PID $APLAY_PID)<br/>-f U8 -r 8000 -c 1<br/>--buffer-size=128<br/>lee del FIFO → DAC"]
    end

    subgraph "Archivos IPC (/tmp)"
        EXPR["expr_file<br/>(expresión compilada)"]
        T["t_file<br/>(contador t actual)"]
    end

    subgraph "Tubería de audio"
        FIFO["audio_fifo<br/>(FIFO / pipe nombrado)"]
    end

    USER -->|"t 8 >> t 5 >> \| t * ff &"| REPL
    REPL -->|"cadena RPN"| RPN
    RPN -->|"expresión compilada<br/>((t>>8)\|(t>>5))*t&255"| MAIN
    MAIN -->|"stop_audio() → kill"| GEN
    MAIN -->|"stop_audio() → kill"| AP
    MAIN -->|"start_audio() → fork"| GEN
    MAIN -->|"start_audio() → fork"| AP
    MAIN -->|"escribe a expr_file"| EXPR
    GEN -->|"lee expr_file"| EXPR
    GEN -->|"escribe t (c/ chunk)"| T
    GEN -->|"bytes U8 (stdout)"| FIFO
    FIFO -->|"bytes U8 (stdin)"| AP
    AP -->|"audio"| USER
    REPL -->|"lee expr_file"| EXPR
    REPL -->|"lee t_file"| T
```

### Flujo de cambio de expresión

```mermaid
sequenceDiagram
    participant U as Usuario
    participant R as REPL
    participant C as rpn_compile
    participant S as stop_audio
    participant G as generator
    participant F as FIFO
    participant A as aplay
    participant E as expr_file
    participant T as t_file

    U->>R: "t ff &"
    R->>C: compilar
    C-->>R: (t&16#ff)
    R->>S: matar pipeline viejo
    S->>G: kill SIGTERM
    S->>A: cierre FIFO → EOF
    A-->>S: exit
    S-->>R: OK
    R->>E: escribir (t&16#ff)
    R->>R: start_audio()
    R->>A: fork aplay --buffer-size=128
    R->>G: fork generator()
    G->>T: leer último t
    G->>E: leer expresión
    G->>G: evaluar chunk<br/>(512 muestras)
    G->>T: escribir t nuevo
    G->>F: escribir bytes al FIFO
    F->>A: aplay reproduce
    A->>U: audio nuevo
    R-->>U: "=> (t&16#ff)"
```

## Explicación

### RPN (Notación Polaca Inversa)

El compilador `rpn_compile()` convierte expresiones en notación polaca inversa
a expresiones aritméticas de bash (`$(( ))`), usando `16#` para literales hex.

| RPN | bash arithmetic |
|-----|----------------|
| `t 1 >>` | `(t>>16#1)` |
| `t 3f &` | `(t&16#3f)` |
| `t 8 >> t 5 >> \| t * 3f &` | `((((t>>16#8)\|(t>>16#5))*t)&16#3f)` |

Operadores disponibles:

`dup swap over drop clr t s ~ + - * / % & | ^ << >>`

### Latencia

El problema central era el buffer interno del FIFO (pipe con nombre):
- El kernel de Linux usa **64 KB** como buffer de pipe por defecto
- A 8000 muestras/segundo × 1 byte/muestra → **8 segundos** de audio acumulado
- Al cambiar la expresión, el nuevo audio quedaba atrás del viejo en el buffer

**Solución**: matar el pipeline entero y recrearlo en cada cambio:
1. `stop_audio()` mata el generador → se cierra el write end del FIFO
2. aplay recibe EOF y termina (~16 ms, un `--buffer-size=128`)
3. Se escribe la nueva expresión a `expr_file`
4. `start_audio()` crea un FIFO nuevo y lanza generador + aplay frescos
5. El generador lee el último `t` de `t_file` para continuar la cuenta

Resultado: ~30 ms de silencio, imperceptible para el oído.

### Historial

- Si `rlwrap` está instalado y la entrada es una terminal, el script se auto‑ejecuta
  con `rlwrap -H ~/.bytebeat_history`
- Las flechas arriba/abajo recuerdan expresiones incluso entre sesiones
- Si `rlwrap` no está disponible, `read -e` de bash provee edición básica
  (flechas laterales, Home, End, Ctrl‑A/E)

### Variables y archivos

| Archivo | Propósito |
|---------|-----------|
| `expr_file` | Expresión compilada (lecta por generador y REPL) |
| `t_file`    | Contador `t` actualizado cada chunk |
| `audio_fifo`| FIFO por donde fluyen los bytes de audio |

Las escrituras a `expr_file` y `t_file` usan escritura a `.tmp` + `mv` para
garantizar atomicidad.

## Ejemplos

```bash
# Tono simple
t ff &

# Barrido descendente (sawtooth lento)
t 8 >>

# Dos tonos mezclados con OR
t 8 >> t 5 >> |

# Ruido pseudoaleatorio
t 1 >> t * t 3f &

# Secuencia rítmica
t 8 >> t a >> ^ t * ff &
```

## Limitaciones

- **Frecuencia**: fija a 8000 Hz (limitación de aplay + bash performance)
- **Mono**: solo un canal
- **U8**: 8 bits sin signo (formato más simple de aplay)
- **Expresiones lentas**: con expresiones muy complejas (~500+ ops), el generador
  puede no alcanzar a producir 512 muestras en 64 ms → clicks/underflows

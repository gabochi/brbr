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
        REPL["REPL<br/>(read -e / rlwrap)"]
        RPN["rpn_compile()<br/>RPN → bash arithmetic"]
        MAIN["pipeline: generator | aplay"]
    end

    subgraph "Pipeline de audio"
        GEN["generator()<br/>(subshell)<br/>lee expr_file,<br/>evalúa $(( expr )),<br/>escribe bytes a stdout"]
        AP["aplay<br/>-f U8 -r 8000 -c 1<br/>--buffer-size=128<br/>lee stdin → DAC"]
    end

    subgraph "Archivos IPC (/tmp)"
        EXPR["expr_file<br/>(expresión compilada)"]
        T["t_file<br/>(contador t actual)"]
    end

    USER -->|"t 8 >> t 5 >> \| t * ff &"| REPL
    REPL -->|"cadena RPN"| RPN
    RPN -->|"expresión compilada<br/>((t>>8)\|(t>>5))*t&255"| MAIN
    MAIN -->|"fork"| GEN
    GEN -->|"pipe (stdout)"| AP
    AP -->|"audio"| USER
    MAIN -->|"escribe a expr_file"| EXPR
    GEN -->|"lee expr_file"| EXPR
    GEN -->|"escribe t (c/ chunk)"| T
    REPL -->|"lee t_file"| T
```

### Flujo de cambio de expresión

```mermaid
sequenceDiagram
    participant U as Usuario
    participant R as REPL
    participant C as rpn_compile
    participant G as generator
    participant A as aplay
    participant E as expr_file
    participant T as t_file

    U->>R: "t ff &"
    R->>C: compilar
    C-->>R: (t&16#ff)
    R->>R: guardar ultima=(t&16#ff)
    R->>G: kill SIGTERM
    Note over G: generator muere →<br/>pipe se cierra
    A-->>A: EOF → exit
    R->>E: escribir (t&16#ff)
    loop
        R->>A: fork aplay --buffer-size=128
        R->>G: fork generator()
        G->>T: leer t_file
        G->>E: leer expr_file
        G->>G: evaluar chunk (512 muestras)
        G->>T: escribir nuevo t
        G->>A: bytes por pipe
    end
    A->>U: audio nuevo
    R-->>U: "=> (t&16#ff)"

    U->>R: "="
    R->>T: leer t_file
    R-->>U: "t=0x1a00  out=0x80 (128)"

    U->>R: "."
    R-->>U: "(t&16#ff)"

    U->>R: "s"
    R->>T: leer t_file
    R-->>U: "expr: (t&16#ff)  t = 0x1a00  out= 0x80 (128)"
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

El pipeline `generator | aplay` usa un pipe de kernel con buffer de 64 KB.
A 8000 Hz eso son ~8 segundos de audio acumulado. Si solo se actualizara la
expresión sin reiniciar el pipeline, el audio nuevo tardaría ese tiempo en
escucharse.

**Solución**: matar y recrear el pipeline entero en cada cambio:
1. `kill "$AUDIO_PID"` → muere aplay → se cierra el pipe → generator recibe SIGPIPE
2. Se escribe la nueva expresión a `expr_file`
3. Se lanza `generator | aplay &` nuevo
4. El generador lee el último `t` de `t_file` para continuar la cuenta

Resultado: ~30 ms de silencio, imperceptible para el oído.

### Historial

- Si `rlwrap` está instalado y la entrada es una terminal, el script se auto‑ejecuta
  con `rlwrap -H ~/.bytebeat_history`
- Las flechas arriba/abajo recuerdan expresiones incluso entre sesiones
- Si `rlwrap` no está disponible, `read -e` de bash provee edición básica
  (flechas laterales, Home, End, Ctrl‑A/E)

### Variables y archivos

| Archivo / Var | Propósito |
|--------------|-----------|
| `expr_file`  | Expresión compilada (lecta por generador cada chunk) |
| `t_file`     | Contador `t` actualizado cada chunk |
| `ultima`     | Última expresión compilada (variable local del REPL) |

Las escrituras a `expr_file` y `t_file` usan escritura a `.tmp` + `mv` para
garantizar atomicidad. El REPL usa la variable `ultima` para `=`, `.`, `s` sin
necesidad de leer `expr_file`.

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

; Host/Pico/8085 round-trip proof using no writable data-bus path.
;
; Host transaction at the Pico-served aperture:
;   $3f00 sequence (published last)
;   $3f01 Pico acknowledgement of the last complete response frame
;   $3f02 payload length, capped here at 64
;   $3f03... payload
;   immediately following payload: CRC-8 over sequence, length, and payload,
;   followed by its inverse
;
; Response frame uses address strobes:
;   read $3fe0 to start
;   transmit sequence, length (9), Port-0 events, RST 5.5-latched Port-1
;   reflex events, cabinet Port 4, per-frame rollover events, and four packed
;   playfield-contact bytes, followed by the packed rotary-key positions, at
;   $23e0-$23ff, and CRC-8 as paired high/low-nibble reads from
;   $3fc0+nibble and $3fd0+nibble
;   read $3fe1 to finish and acknowledge the host sequence

; Reserve only the last 256 bytes of ROM7, leaving ROM3, the ROM7 prefix,
; and the WS2812 data pin alone. The host's USB protocol is unchanged.
APERTURE_HI EQU #3f
HOST_SEQUENCE EQU #3f00
CPU_ACK EQU HOST_SEQUENCE+#01
HOST_LENGTH EQU HOST_SEQUENCE+#02
HOST_PAYLOAD EQU HOST_SEQUENCE+#03
RESPONSE_START EQU HOST_SEQUENCE+#e0
RESPONSE_END EQU HOST_SEQUENCE+#e1

; Diagnostic shadows placed at locations used as ordinary state by the original
; ROM ($2191 CONTROL_FLAGS and $2192 GAME_STATE2). Real-hardware tests show that
; even $2192 sometimes changes after a store, so neither byte is trusted as the
; authority for reflex-coil safety; the 8085's RST 5.5 mask is authoritative.
REFLEX_ENABLED EQU #2191
REFLEX_PRECOMMAND EQU #2192
LOCAL_LENGTH EQU #2202
LOCAL_PAYLOAD EQU #2203
LOCAL_PENDING_SEQUENCE EQU #2243
LOCAL_CRC EQU #2244
LOCAL_LAMP_BYTES EQU #2245
LOCAL_SWITCH_0 EQU #224a
LOCAL_SWITCH_1 EQU #224b
LOCAL_SWITCH_4 EQU #224c
LOCAL_SWITCH_DMA EQU #224d
PREVIOUS_SWITCH_DMA EQU #226d
LOCAL_SWITCH_5 EQU #228d
LOCAL_CRC_COMPLEMENT EQU #228e
REFLEX_EVENT_LATCH EQU #228f
CABINET_EVENT_LATCH EQU #2290
REFLEX_COIL_TIMERS EQU #2291
; Bumper/slingshot lease in board-periodic timer ticks.  Twelve ticks gives
; the pop bumpers a slightly stronger, more satisfying real-machine pull.
REFLEX_PULSE_TICKS EQU #0c
CUP_COIL_TIMERS EQU #2297
CUP_COMMAND_BYTE EQU #229d
PREVIOUS_CUP_COMMAND EQU #229f
DISCARD_BOOT_COMMAND EQU #22a0
TRAP_COUNT EQU #22a1
RESET_COUNT EQU #22a2
FLIPPER_COIL_TIMERS EQU #22a3
LAUNCHER_COIL_TIMER EQU #22a5
PREVIOUS_LAUNCH_COMMAND EQU #22a6
FLIPPER_PWM_MASK EQU #22a7
; Thirteen $00/$10 active-low latches for the eight rollovers followed by the
; five standups.  The DMA-update ISR ANDs each raw source into its latch; a
; closure therefore survives until the next host response consumes it.
; The standup bar is not in DMA RAM: Port-1 bit 6 is already retained in
; REFLEX_EVENT_LATCH by REFLEX_SWITCH_ISR.
SENSITIVE_SWITCH_SHADOW EQU #22a8
SENSITIVE_SWITCH_COUNT EQU #0d
; Port 3 rotary position in the high nibble, Port 2 rotary position in the low.
; This matches the original game's packed PRICE_1/2/3 representation.
LOCAL_ROTARY_POSITIONS EQU #22b5
SWITCH_DMA_SOURCE EQU #23e0
SWITCH_CHANGE_DISPLAY EQU #23d3
MAX_PAYLOAD EQU #40
LEGACY_CONTROL_LENGTH EQU #06
CONTROL_LENGTH EQU #08
DISPLAY_BYTE_COUNT EQU #20
LEGACY_DISPLAY_COMMAND_LENGTH EQU #26
DISPLAY_COMMAND_LENGTH EQU #28
DISPLAY_LAMP_BITMAP_COMMAND_LENGTH EQU #2b
AY_COMMAND_MIN_LENGTH EQU #2d
AY_COMMAND_MAX_PLUS_ONE EQU #3c
DISPLAY_PAYLOAD EQU LOCAL_PAYLOAD+#06
LAMP_BITMAP_PAYLOAD EQU LOCAL_PAYLOAD+#26
AY_MASK_PAYLOAD EQU LOCAL_PAYLOAD+#2b
AY_VALUES_PAYLOAD EQU LOCAL_PAYLOAD+#2d
STACK_TOP EQU #23c0

        ORG #0000
        JMP RESET_ENTRY

; 8085 TRAP is non-maskable. The real board asserts it repeatedly, so treating
; every occurrence as cold initialization destroys the arbiter's state. Count
; it visibly while preserving PSW, then return to the interrupted work.
        ORG #0024
        JMP TRAP_ENTRY

; Port 1 asserts RST 5.5 for the latency-sensitive bumper, sling, and shared
; standup-bar inputs. Preserve every bit observed between host transactions.
        ORG #002c
        JMP REFLEX_SWITCH_ISR

; Port 0 asserts RST 6.5 for the original game's periodic/internal sources and
; momentary cabinet controls.
        ORG #0034
        JMP CABINET_SWITCH_ISR

        ORG #0040
RESET_ENTRY:
        DI
        LXI SP,STACK_TOP
; Preserve one retained byte across our deliberate full-RAM clear. Its absolute
; value after the very first installation is unimportant; every subsequent
; genuine RESET entry increments it, while TRAP does not.
        LDA RESET_COUNT
        ADI #01
        DAA
        MOV C,A
; Visible cold-entry witness, deliberately confined to the reset vector so a
; TRAP cannot restart the delay. De-energize every coil first, light lamp output
; 13 (cup #5) for roughly 0.26 s at 1.5 MHz, then proceed to normal START.
        MVI A,#ff
        OUT #05
        OUT #06
        OUT #07
        OUT #08
        OUT #00
        OUT #01
        OUT #02
        OUT #03
        OUT #04
        MVI A,#df
        OUT #01
        LXI D,#4000
RESET_WITNESS_DELAY:
        DCX D
        MOV A,D
        ORA E
        JNZ RESET_WITNESS_DELAY
        MVI A,#ff
        OUT #01
; Genuine RESET only, with coils off and interrupts disabled. Do not touch
; C: it carries the retained reset count through the full RAM clear.
        IN #04
        ANI #40
        JZ START
        LDA #3fe2
        LDA #3fe7
        LDA #3fed
        JMP START

TRAP_ENTRY:
        PUSH PSW
        LDA TRAP_COUNT
        ADI #01
        DAA
        STA TRAP_COUNT
        STA SWITCH_CHANGE_DISPLAY+#01
        POP PSW
        RET

START:
        DI
        LXI SP, STACK_TOP
; All eight lamp banks are active-low. Start with every output dark, including
; the three banks beyond today's 0-37 lamp test range.
        MVI A,#ff
        OUT #00
        OUT #01
        OUT #02
        OUT #03
        OUT #04
        OUT #0d
        OUT #0e
        OUT #0f
; Coil outputs are also active-low. Keep every mechanism de-energized until a
; reflex event explicitly starts a bounded local lease.
        OUT #05
        OUT #06
        OUT #07
        OUT #08
; Initialize the optional AY-3-8912 muted, then enable its shared downstream
; audio path once. Host register diffs can subsequently control R0-R13 without
; touching the legacy 566 pitch port.
        CALL INITIALIZE_AY
; Match the original initialization reached from both reset and TRAP ($0069).
; Ports $0d/$0e also acknowledge the two interrupt-source encoders, so walking
; their selector values from seven through zero may reset more than lamp state.
        MVI A,#07
RESET_INTERRUPT_ENCODERS:
        OUT #0e
        OUT #0d
        DCR A
        JP RESET_INTERRUPT_ENCODERS
; The original motherboard retains the entire 1 KiB RAM image. Never trust it
; across reset: interrupted writes and previous experimental state can leave
; both ordinary variables and output state inconsistent. Coils are already off
; and interrupts remain disabled, so clearing through the future stack area is
; safe here (nothing has been pushed yet).
        LXI H,#2000
        MVI B,#04
        XRA A
CLEAR_RAM_PAGE:
        MOV M,A
        INR L
        JNZ CLEAR_RAM_PAGE
        INR H
        DCR B
        JNZ CLEAR_RAM_PAGE

; The full clear deliberately erases the old diagnostic and RESET_COUNT. Restore
; the count carried in C. In RAM-byte order this is 01 TT RR; the physical
; display presents those bytes as RR TT 01: retained genuine-reset count,
; TRAP count since this reset, and a fixed marker.
        MOV A,C
        STA SWITCH_CHANGE_DISPLAY+#02
        STA RESET_COUNT
        XRA A
        STA TRAP_COUNT
        STA SWITCH_CHANGE_DISPLAY+#01
        MVI A,#01
        STA SWITCH_CHANGE_DISPLAY
        XRA A

        STA REFLEX_EVENT_LATCH
        STA CABINET_EVENT_LATCH
        STA PREVIOUS_CUP_COMMAND
        LXI H,REFLEX_COIL_TIMERS
        MVI B,#0c
CLEAR_LOCAL_COIL_TIMERS:
        MOV M,A
        INX H
        DCR B
        JNZ CLEAR_LOCAL_COIL_TIMERS
        STA FLIPPER_COIL_TIMERS
        STA FLIPPER_COIL_TIMERS+#01
        STA LAUNCHER_COIL_TIMER
        STA PREVIOUS_LAUNCH_COMMAND
        MVI A,#ff
        STA FLIPPER_PWM_MASK
; Boot inhibited: only a validated host command may enable local reflexes.
        MVI A,#00
        STA REFLEX_ENABLED
; Establish a baseline for the raw inductive samples. Subsequent transactions
; ignore normal low-nibble measurement jitter and display the highest-numbered
; contact whose $10 state bit changed as three hex byte pairs: contact number
; (01-20), new sample, previous sample. A clear $10 bit means ball present.
        LXI H,SWITCH_DMA_SOURCE
        LXI D,PREVIOUS_SWITCH_DMA
        MVI B,#20
INITIALIZE_SWITCH_BASELINE:
        MOV A,M
        STAX D
        INX H
        INX D
        DCR B
        JNZ INITIALIZE_SWITCH_BASELINE
; Clear the selected-contact sticky latches to their active-low "not seen"
; state, then establish their first DMA sample before entering the game loop.
        MVI A,#10
        LXI H,SENSITIVE_SWITCH_SHADOW
        MVI B,SENSITIVE_SWITCH_COUNT
CLEAR_SENSITIVE_SWITCH_SHADOW:
        MOV M,A
        INX H
        DCR B
        JNZ CLEAR_SENSITIVE_SWITCH_SHADOW
        CALL LATCH_SENSITIVE_SWITCHES
; Acknowledge stale sources, then unmask RST 5.5 and RST 6.5 while leaving
; RST 7.5 masked. RST 5.5 drives the six local reflex coils; RST 6.5 supplies
; their bounded expiration cadence.
        IN #01
        IN #00
        MVI A,#0c
        SIM
; One-way host-to-8085 diagnostic mode. Adopt the current sequence as the
; baseline so retained pre-reset data is ignored. Only a later host update is
; acted upon; there is deliberately no CPU acknowledgement or response.
READ_INITIAL_HOST_SEQUENCE:
        LDA HOST_SEQUENCE
        MOV B,A
        LDA HOST_SEQUENCE
        CMP B
        JNZ READ_INITIAL_HOST_SEQUENCE
        MOV C,A
        JMP POLL_HOST

POLL_HOST:
; Do not hammer the physical ROM7 aperture at the maximum 8085 bus rate while
; idle. The Pico must also satisfy timing-critical instruction fetches from the
; four ROM chip selects. About 128 short loop iterations gives roughly a 1 ms
; mailbox cadence at 1.5 MHz, still far faster than the USB host round trip.
        MVI A,#80
IDLE_POLL_DELAY:
        DCR A
        JNZ IDLE_POLL_DELAY
; Open one bounded interrupt window per poll. The former single-NOP window was
; only about 2.7 us at 1.5 MHz and could miss a short Start-button encoder
; pulse. Sixteen delay iterations hold the safe idle window open for roughly
; 150 us, while DI still protects every aperture read below. An accepted ISR
; returns with interrupts disabled; the delay then simply finishes that poll.
        EI
        MVI A,#10
CABINET_SAMPLE_WINDOW:
        DCR A
        JNZ CABINET_SAMPLE_WINDOW
        DI
; Decode the rotary-key positions even when no USB host is connected, so the
; next response already contains a current value. Do not manifest this
; diagnostic in any display; the host owns all display bytes.
        CALL READ_ROTARY_POSITIONS
        STA LOCAL_ROTARY_POSITIONS
        LDA HOST_SEQUENCE
        MOV B,A
        LDA HOST_SEQUENCE
        CMP B
        JNZ POLL_HOST
        CMP C
        JZ POLL_HOST
; Mailbox validation and response run with interrupts disabled. Force an active
; held flipper on across that bounded critical section so an OFF carrier phase
; cannot be stretched long enough for the return spring to win. The Port-6
; helper preserves B because B still contains the pending host sequence here.
        LXI H,FLIPPER_COIL_TIMERS
        MOV A,M
        INX H
        ORA M
        JZ RECEIVE_HOST_TRANSACTION
        MVI A,#ff
        STA FLIPPER_PWM_MASK
        CALL WRITE_LOCAL_COIL_PORT6
        JMP RECEIVE_HOST_TRANSACTION

RECEIVE_HOST_TRANSACTION:
        MOV A,B
        STA LOCAL_PENDING_SEQUENCE

        LDA HOST_LENGTH
        CPI MAX_PAYLOAD+#01
        JC LENGTH_OK
        MVI A, MAX_PAYLOAD
LENGTH_OK:
        STA LOCAL_LENGTH
        ORA A
        JZ VALIDATE_HOST_TRANSACTION

        MOV B,A
        LXI H, HOST_PAYLOAD
        LXI D, LOCAL_PAYLOAD
COPY_PAYLOAD:
        MOV A,M
        STAX D
        INX H
        INX D
        DCR B
        JNZ COPY_PAYLOAD
; HOST_PAYLOAD is immutable after the Pico publishes HOST_SEQUENCE.  Permit
; real-time switch work only at a byte boundary, after its private copy is
; complete; LOCAL_PAYLOAD is not shared with either ISR.
        CALL APERTURE_INTERRUPT_WINDOW

VALIDATE_HOST_TRANSACTION:
; Validate the host's CRC before accepting its sequence. If an aperture read
; was corrupted, retry the unchanged mailbox instead of acknowledging it.
        MVI D,#00
        LDA LOCAL_PENDING_SEQUENCE
        CALL CRC_UPDATE
        LDA LOCAL_LENGTH
        CALL CRC_UPDATE
        LDA LOCAL_LENGTH
        ORA A
        JZ COMPARE_HOST_CRC
        MOV B,A
        LXI H,LOCAL_PAYLOAD
CRC_HOST_PAYLOAD:
        MOV A,M
        CALL CRC_UPDATE
        INX H
        DCR B
        JNZ CRC_HOST_PAYLOAD
; The CRC is now private state in D/LOCAL_CRC; admit a pending switch before
; comparing it with the still-published mailbox trailer.
        CALL APERTURE_INTERRUPT_WINDOW

COMPARE_HOST_CRC:
        MOV A,D
        STA LOCAL_CRC
        CMA
        STA LOCAL_CRC_COMPLEMENT
        LXI H,HOST_PAYLOAD
        LDA LOCAL_LENGTH
        MOV E,A
        MVI D,#00
        DAD D
        MOV A,M
        LXI H,LOCAL_CRC
        CMP M
        JNZ POLL_HOST
        LXI H,HOST_PAYLOAD
        LDA LOCAL_LENGTH
        MOV E,A
        MVI D,#00
        DAD D
        INX H
        MOV A,M
        LXI H,LOCAL_CRC_COMPLEMENT
        CMP M
        JNZ POLL_HOST

; Read the complete published transaction a second time before acting on it.
; The Pico publishes sequence last, but a marginal aperture bus read has on
; rare occasions combined a new sequence with the preceding payload. CRC-8
; normally rejects that; this byte-for-byte second pass makes acceptance
; independent of a lucky checksum/read error.
VERIFY_HOST_SEQUENCE:
        LDA HOST_SEQUENCE
        MOV B,A
        LDA HOST_SEQUENCE
        CMP B
        JNZ VERIFY_HOST_SEQUENCE
        LXI H,LOCAL_PENDING_SEQUENCE
        CMP M
        JNZ POLL_HOST
VERIFY_HOST_LENGTH:
        LDA HOST_LENGTH
        MOV B,A
        LDA HOST_LENGTH
        CMP B
        JNZ VERIFY_HOST_LENGTH
        LXI H,LOCAL_LENGTH
        CMP M
        JNZ POLL_HOST
        ORA A
        JZ VERIFY_HOST_CRC_AGAIN
        MOV B,A
        LXI H,HOST_PAYLOAD
        LXI D,LOCAL_PAYLOAD
VERIFY_HOST_PAYLOAD:
        MOV A,M
        XCHG
        CMP M
        XCHG
        JNZ POLL_HOST
        INX H
        INX D
        DCR B
        JNZ VERIFY_HOST_PAYLOAD
; The byte-for-byte stability pass is also complete.  An ISR cannot alter
; LOCAL_PAYLOAD, so this is another safe preemption point.
        CALL APERTURE_INTERRUPT_WINDOW
VERIFY_HOST_CRC_AGAIN:
        LXI H,HOST_PAYLOAD
        LDA LOCAL_LENGTH
        MOV E,A
        MVI D,#00
        DAD D
        MOV A,M
        LXI H,LOCAL_CRC
        CMP M
        JNZ POLL_HOST
        LXI H,HOST_PAYLOAD
        LDA LOCAL_LENGTH
        MOV E,A
        MVI D,#00
        DAD D
        INX H
        MOV A,M
        LXI H,LOCAL_CRC_COMPLEMENT
        CMP M
        JNZ POLL_HOST

; A compact "AY" command changes sound registers without disturbing any lamp,
; display, mechanism, or reflex state. Full game frames retain their established
; manifestation order and may append the same AY mask/value representation.
        LDA LOCAL_LENGTH
        CPI #04
        JC MANIFEST_FULL_GAME_FRAME
        LDA LOCAL_PAYLOAD
        CPI #41
        JNZ MANIFEST_FULL_GAME_FRAME
        LDA LOCAL_PAYLOAD+#01
        CPI #59
        JNZ MANIFEST_FULL_GAME_FRAME
        CALL MANIFEST_AY_COMMANDS
        CALL APERTURE_INTERRUPT_WINDOW
        JMP CAPTURE_HOST_RESPONSE

MANIFEST_FULL_GAME_FRAME:
        CALL MANIFEST_LAMP_COMMAND
        CALL MANIFEST_CONTROL_COMMANDS
        CALL MANIFEST_DISPLAY_COMMANDS
        CALL MANIFEST_AY_COMMANDS
; All externally visible frame state has now been committed.  Do not allow an
; ISR between the individual manifest routines, but let one run before the
; short atomic response snapshot below.
        CALL APERTURE_INTERRUPT_WINDOW
        JMP CAPTURE_HOST_RESPONSE

CAPTURE_HOST_RESPONSE:
; Capture one coherent input snapshot for this transaction. Retransmissions
; reuse these bytes rather than changing the response underneath its sequence.
; Atomically consume the Port-0 and Port-1 events accumulated by their ISRs.
        DI
        LDA CABINET_EVENT_LATCH
        STA LOCAL_SWITCH_0
        XRA A
        STA CABINET_EVENT_LATCH
        LDA REFLEX_EVENT_LATCH
        STA LOCAL_SWITCH_1
        XRA A
        STA REFLEX_EVENT_LATCH
; Cabinet controls do not need interrupt latency; sample Port 4 once per host
; transaction. Port 5 contains DIP switches and is intentionally omitted in
; aperture mode. The fourth event byte is rebuilt from the eight rollover
; latches below; the separate packed-contact trailer follows below.
        IN #04
        STA LOCAL_SWITCH_4
; Decode both pricing rotaries after preserving Port 4's raw cabinet levels.
; The packed byte is protocol-only; the host remains the sole display owner.
        CALL READ_ROTARY_POSITIONS
        STA LOCAL_ROTARY_POSITIONS
        XRA A
        STA LOCAL_SWITCH_5
; The motherboard's 32-byte scan image stores one meaningful state bit ($10)
; per contact. Pack all 32 contacts into four bytes for the aperture response,
; rather than transporting 28 legacy padding bytes. Work backward within each
; group: CPI #10 puts Carry=1 for a closed (clear-$10) contact, then RAL puts
; it in its natural contact-number bit position (slot 24 in bit 0 through
; slot 31 in bit 7, and likewise for the other groups).
        LXI H,SWITCH_DMA_SOURCE+#1f
        LXI D,LOCAL_SWITCH_DMA+#03
        MVI B,#04
PACK_SWITCH_GROUP:
; DE is the output pointer, so keep the packed byte in C rather than E.
; Save the four-group count while B becomes this group's eight-bit counter.
        PUSH B
        MVI C,#00
        MVI B,#08
PACK_SWITCH_BIT:
        MOV A,M
        ANI #10
        CPI #10
        MOV A,C
        RAL
        MOV C,A
        DCX H
        DCR B
        JNZ PACK_SWITCH_BIT
        MOV A,C
        STAX D
        DCX D
        POP B
        DCR B
        JNZ PACK_SWITCH_GROUP
; Overlay the thirteen per-frame closure latches on the ordinary instantaneous
; packed snapshot, then reset them.  Thus a short selected-switch hit that
; opened again before this response is still visible to Python.  The first
; eight entries also recreate the established rollover-event byte.
        CALL MERGE_SENSITIVE_SWITCH_SHADOW
        LDA LOCAL_PENDING_SEQUENCE
        MOV C,A

TRANSMIT_RESPONSE:
        LDA RESPONSE_START
        MVI D,#00
        MOV A,C
        CALL SEND_BYTE
; Compact response: sequence plus 4 event bytes, 4 packed switch bytes, and
; one packed rotary-position byte,
; without payload echo. The Python host expands the packed contacts back to
; its established 32-entry DMA image.
        MVI A,#09
        NOP
        NOP
        NOP
        CALL SEND_BYTE
; A response byte is complete only after SEND_BYTE has emitted both address
; nibbles.  The Pico's transmitter may safely remain open across this bounded
; pause; never open an interrupt window inside SEND_RAW_BYTE itself.
        CALL APERTURE_INTERRUPT_WINDOW

        JMP SEND_SWITCH_SNAPSHOT
        ORA A
        JZ SEND_SWITCH_SNAPSHOT
        MOV B,A
        LXI H, LOCAL_PAYLOAD
SEND_PAYLOAD:
        MOV A,M
        CALL SEND_BYTE
        INX H
        DCR B
        JNZ SEND_PAYLOAD

SEND_SWITCH_SNAPSHOT:
        LDA LOCAL_SWITCH_0
        CALL SEND_BYTE
        LDA LOCAL_SWITCH_1
        CALL SEND_BYTE
        CALL APERTURE_INTERRUPT_WINDOW
        LDA LOCAL_SWITCH_4
        CALL SEND_BYTE
        LDA LOCAL_SWITCH_5
        CALL SEND_BYTE
        CALL APERTURE_INTERRUPT_WINDOW
        MVI B,#04
        LXI H,LOCAL_SWITCH_DMA
SEND_SWITCH_DMA:
        MOV A,M
        CALL SEND_BYTE
        INX H
        DCR B
        JNZ SEND_SWITCH_DMA
        LDA LOCAL_ROTARY_POSITIONS
        CALL SEND_BYTE
        CALL APERTURE_INTERRUPT_WINDOW

FINISH_RESPONSE:
        MOV A,D
        CALL SEND_RAW_BYTE
        LDA RESPONSE_END
        JMP POLL_HOST

; Return the two ten-position pricing rotaries in the same packed-BCD form
; used by the original ROM: Port 3 in the high nibble, Port 2 in the low.
; Each 0-7 input is active low and one-hot. Port 4 extends the first key with
; bits 0/1 and the second with bits 2/3 for positions 8/9 respectively.
READ_ROTARY_POSITIONS:
        PUSH B
        PUSH H
        IN #02
        CMA
        MOV L,A
        IN #04
        CMA
        ANI #03
        MOV H,A
        MVI B,#0f
DECODE_ROTARY_LOW:
        DAD H
        JC DECODE_ROTARY_HIGH_INPUT
        DCR B
        JNZ DECODE_ROTARY_LOW

DECODE_ROTARY_HIGH_INPUT:
        IN #03
        CMA
        MOV L,A
        IN #04
        CMA
        ANI #0c
        RAR
        RAR
        MOV H,A
        MVI C,#0f
DECODE_ROTARY_HIGH:
        DAD H
        JC PACK_ROTARY_POSITIONS
        DCR C
        JNZ DECODE_ROTARY_HIGH

PACK_ROTARY_POSITIONS:
        MOV A,C
        RLC
        RLC
        RLC
        RLC
        ANI #f0
        ORA B
        POP H
        POP B
        RET

; Retained temporarily for comparison, but unreachable in the echo-only test.
WAIT_FOR_NEXT_OR_RETRY:
        MVI E,#ff
WAIT_FOR_NEXT_SEQUENCE:
        MVI A,#80
RESPONSE_POLL_DELAY:
        DCR A
        JNZ RESPONSE_POLL_DELAY
; Host traffic must not starve the real-time switch handlers. The first version
; reached this loop after a response with interrupts still disabled, making
; reflexes weak while the client was active and leaving them that way after a
; disconnected client. Open the same bounded idle window used by POLL_HOST
; before each stable sequence probe.
        EI
        MVI A,#10
RESPONSE_INTERRUPT_WINDOW:
        DCR A
        JNZ RESPONSE_INTERRUPT_WINDOW
        DI
        LDA HOST_SEQUENCE
        MOV B,A
        LDA HOST_SEQUENCE
        CMP B
        JNZ WAIT_FOR_NEXT_SEQUENCE
        CMP C
        JNZ RECEIVE_HOST_TRANSACTION
        DCR E
        JNZ WAIT_FOR_NEXT_SEQUENCE
        JMP TRANSMIT_RESPONSE

; Open the same approximately 150 us switch-admission window used while
; polling an idle mailbox, but preserve the caller's accumulator and flags.
; The RST handlers preserve BC/DE/HL as well and return with interrupts
; disabled, so a transaction resumes at this explicit byte-level checkpoint
; without nested ISR work or partially emitted aperture nibbles.
APERTURE_INTERRUPT_WINDOW:
        PUSH PSW
        EI
        MVI A,#10
APERTURE_INTERRUPT_DELAY:
        DCR A
        JNZ APERTURE_INTERRUPT_DELAY
        DI
        POP PSW
        RET

; RST 6.5 uses the same priority/acknowledge shape as the reflex handler, but
; reads Port 0 and acknowledges the selected source through output port $0d.
CABINET_SWITCH_ISR:
        PUSH PSW
        PUSH B
        PUSH D
        PUSH H
        IN #00
        ORA A
        JNZ CABINET_SWITCH_ACTIVE
        CALL ADVANCE_FLIPPER_PWM
        JMP CABINET_SWITCH_DONE
CABINET_SWITCH_ACTIVE:
        MVI B,#00
FIND_CABINET_BIT:
        RAR
        JC CABINET_BIT_FOUND
        INR B
        JMP FIND_CABINET_BIT
CABINET_BIT_FOUND:
        MOV A,B
        CMA
        OUT #0d
; Acknowledge the selected encoder source before spending time on PWM.
        CALL ADVANCE_FLIPPER_PWM
; The physical flipper contacts are fanned into Port 0 bits 4/5 for their
; latency-sensitive coil action. Fire a bounded local impulse before doing
; ordinary event bookkeeping for the host.
        CALL FIRE_FLIPPER_COIL
; Port-0 source bit 1 announces a playfield-DMA update. Latch the eight
; rollovers and five standups immediately, rather than waiting for the next
; host frame.
        MOV A,B
        CPI #01
        JNZ CABINET_SENSITIVE_SCAN_DONE
        CALL LATCH_SENSITIVE_SWITCHES
CABINET_SENSITIVE_SCAN_DONE:
; Port-0 bit zero is the board's periodic source and supplies the expiration
; cadence. Acknowledge it before doing the timer work, and do not burden the
; higher-priority RST 6.5 path for DMA/cabinet events with a timer scan.
        MOV A,B
        ORA A
        JNZ CABINET_TIMER_DONE
        CALL REFLEX_TIMER_TICK
CABINET_TIMER_DONE:

        MVI C,#01
        MOV A,B
        ORA A
        JZ CABINET_MASK_READY
BUILD_CABINET_MASK:
        MOV A,C
        RLC
        MOV C,A
        DCR B
        JNZ BUILD_CABINET_MASK
CABINET_MASK_READY:
        MOV A,C
        LXI H,CABINET_EVENT_LATCH
        ORA M
        MOV M,A
CABINET_SWITCH_DONE:
        POP H
        POP D
        POP B
        POP PSW
        RET

; Port-0 bit 4 is the right flipper (coil 12, port 6 bit 4); bit 5 is the left
; flipper (coil 13, port 6 bit 5). Start with ten timer ticks at full power.
; ADVANCE_FLIPPER_PWM subsequently renews a held contact at $09, where the
; timer's $10 bit is clear and the interrupt-driven 50% hold carrier applies.
FIRE_FLIPPER_COIL:
        LDA REFLEX_ENABLED
        ORA A
        RZ
        MOV A,B
        CPI #04
        RC
        CPI #06
        RNC
        PUSH B
        SUI #04
        MOV E,A
        MVI D,#00
        LXI H,FLIPPER_COIL_TIMERS
        DAD D
        MOV A,M
        ORA A
        JNZ FLIPPER_COIL_DONE
        MVI M,#19
        CALL WRITE_LOCAL_COILS
FLIPPER_COIL_DONE:
        POP B
        RET

; The two interrupt lines alternate at about 454 edges per second. Toggle both
; flipper bits on every accepted edge for the 227 Hz, 50% carrier proven by
; ppm_hold_pwm on the physical machine. Timer bit $10 preserves full pull-in.
; After pull-in, Port 4 supplies held levels: $20 right and $40 left.
ADVANCE_FLIPPER_PWM:
; With no active flipper, leave the carrier and Port 6 untouched. This is the
; overwhelmingly common path and keeps switch interrupts close to stock cost.
        LXI H,FLIPPER_COIL_TIMERS
        MOV A,M
        INX H
        ORA M
        RZ

        LXI H,FLIPPER_PWM_MASK
        MOV A,M
        XRI #30
        MOV M,A

        LXI H,FLIPPER_COIL_TIMERS
        MOV A,M
        ORA A
        JZ CHECK_LEFT_FLIPPER_HOLD
        ANI #10
        JNZ CHECK_LEFT_FLIPPER_HOLD
        IN #04
        ANI #20
        JZ RELEASE_RIGHT_FLIPPER
        MVI M,#09
        JMP CHECK_LEFT_FLIPPER_HOLD
RELEASE_RIGHT_FLIPPER:
        MVI M,#00

CHECK_LEFT_FLIPPER_HOLD:
        INX H
        MOV A,M
        ORA A
        JZ WRITE_FLIPPER_PWM
        ANI #10
        JNZ WRITE_FLIPPER_PWM
        IN #04
        ANI #40
        JZ RELEASE_LEFT_FLIPPER
        MVI M,#09
        JMP WRITE_FLIPPER_PWM
RELEASE_LEFT_FLIPPER:
        MVI M,#00

WRITE_FLIPPER_PWM:
        CALL WRITE_LOCAL_COIL_PORT6
        RET

; RST 5.5 is generated by the dedicated fast-switch hardware. The original
; game selects only the lowest asserted Port-1 bit, then writes the inverse of
; its bit number to port $0e before dispatch. Preserve that hardware handshake
; while replacing the dispatch with a one-hot event latch for the host.
REFLEX_SWITCH_ISR:
        PUSH PSW
        PUSH B
        PUSH D
        PUSH H
        IN #01
        ORA A
        JNZ REFLEX_SWITCH_ACTIVE
        CALL ADVANCE_FLIPPER_PWM
        JMP REFLEX_SWITCH_DONE
REFLEX_SWITCH_ACTIVE:
        MVI B,#00
FIND_REFLEX_BIT:
        RAR
        JC REFLEX_BIT_FOUND
        INR B
        JMP FIND_REFLEX_BIT
REFLEX_BIT_FOUND:
; This seemingly lamp-like write is present in the original RST 5.5 handler
; and appears necessary to acknowledge or advance the fast-switch hardware.
        MOV A,B
        CMA
        OUT #0e
; Acknowledge the selected encoder source before spending time on PWM.
        CALL ADVANCE_FLIPPER_PWM
        CALL FIRE_REFLEX_COIL

; Convert the selected bit number back to a one-hot event mask.
        MVI C,#01
        MOV A,B
        ORA A
        JZ REFLEX_MASK_READY
BUILD_REFLEX_MASK:
        MOV A,C
        RLC
        MOV C,A
        DCR B
        JNZ BUILD_REFLEX_MASK
REFLEX_MASK_READY:
        MOV A,C
        LXI H,REFLEX_EVENT_LATCH
        ORA M
        MOV M,A
REFLEX_SWITCH_DONE:
        POP H
        POP D
        POP B
        POP PSW
        RET

; Port-1 bits 0-5 map to the six direct-action bumper/slingshot coils. Bit 6
; is the common standup bar and deliberately remains a host-only event.
; A nonzero timer is never renewed, so a stuck or bouncing input cannot extend
; one pulse indefinitely.
FIRE_REFLEX_COIL:
; RST 5.5's mask bit inside the 8085 is the authoritative reflex-enable state.
; Do not trust motherboard RAM for this safety decision.
        RIM
        ANI #01
        RNZ
        MOV A,B
        CPI #06
        RNC
        MOV E,A
        MVI D,#00
        LXI H,REFLEX_COIL_TIMERS
        DAD D
        MOV A,M
        ORA A
        RNZ
        MVI M,REFLEX_PULSE_TICKS
        CALL WRITE_LOCAL_COILS
        RET

REFLEX_TIMER_TICK:
        LXI H,REFLEX_COIL_TIMERS
        MVI B,#0c
DECREMENT_LOCAL_COIL_TIMER:
        MOV A,M
        ORA A
        JZ NEXT_LOCAL_COIL_TIMER
        DCR M
NEXT_LOCAL_COIL_TIMER:
        INX H
        DCR B
        JNZ DECREMENT_LOCAL_COIL_TIMER
        LXI H,FLIPPER_COIL_TIMERS
        MVI B,#02
DECREMENT_FLIPPER_COIL_TIMER:
        MOV A,M
        ORA A
        JZ NEXT_FLIPPER_COIL_TIMER
        DCR M
NEXT_FLIPPER_COIL_TIMER:
        INX H
        DCR B
        JNZ DECREMENT_FLIPPER_COIL_TIMER
        LDA LAUNCHER_COIL_TIMER
        ORA A
        JZ LOCAL_COIL_TIMERS_READY
        DCR A
        STA LAUNCHER_COIL_TIMER
LOCAL_COIL_TIMERS_READY:
        CALL WRITE_LOCAL_COILS
        RET

; Carrier-edge fast path for Port 6, which contains two reflex mechanisms and
; both flippers. Preserve B: the mailbox caller keeps its pending sequence in B.
WRITE_LOCAL_COIL_PORT6:
        PUSH B
        MVI B,#00
        RIM
        ANI #01
        JNZ OUTPUT_LOCAL_COIL_PORT6

        LXI H,REFLEX_COIL_TIMERS
        MOV A,M
        ORA A
        JZ FAST_REFLEX_COIL_3
        MVI A,#08
        ORA B
        MOV B,A
FAST_REFLEX_COIL_3:
        LXI H,REFLEX_COIL_TIMERS+#03
        MOV A,M
        ORA A
        JZ FAST_RIGHT_FLIPPER
        MVI A,#04
        ORA B
        MOV B,A

FAST_RIGHT_FLIPPER:
        LXI H,FLIPPER_COIL_TIMERS
        MOV A,M
        ORA A
        JZ FAST_LEFT_FLIPPER
        ANI #10
        JNZ FAST_RIGHT_FLIPPER_ON
        LDA FLIPPER_PWM_MASK
        ANI #10
        JZ FAST_LEFT_FLIPPER
FAST_RIGHT_FLIPPER_ON:
        MVI A,#10
        ORA B
        MOV B,A

FAST_LEFT_FLIPPER:
        LXI H,FLIPPER_COIL_TIMERS+#01
        MOV A,M
        ORA A
        JZ OUTPUT_LOCAL_COIL_PORT6
        ANI #10
        JNZ FAST_LEFT_FLIPPER_ON
        LDA FLIPPER_PWM_MASK
        ANI #20
        JZ OUTPUT_LOCAL_COIL_PORT6
FAST_LEFT_FLIPPER_ON:
        MVI A,#20
        ORA B
        MOV B,A

OUTPUT_LOCAL_COIL_PORT6:
        MOV A,B
        CMA
        OUT #06
        POP B
        RET

; Build active-high logical state from the local timers, then complement it for
; the motherboard's active-low coil ports. Reflex mapping from the ROM vectors:
;   Port-1 bit 0 -> coil 11 -> port 6 bit 3
;   Port-1 bit 1 -> coil 16 -> port 7 bit 0
;   Port-1 bit 2 -> coil 17 -> port 7 bit 1
;   Port-1 bit 3 -> coil 10 -> port 6 bit 2
;   Port-1 bit 4 -> coil 19 -> port 7 bit 3
;   Port-1 bit 5 -> coil 20 -> port 7 bit 4
WRITE_LOCAL_COILS:
        PUSH B
        MVI B,#00
        MVI C,#00
        MVI D,#00
        MVI E,#00
        LXI H,REFLEX_COIL_TIMERS

; Enforce the internal RST 5.5 mask again at the final hardware-output boundary.
        RIM
        ANI #01
        JNZ READ_CUP_COILS

        MOV A,M
        ORA A
        JZ REFLEX_COIL_1
        MVI A,#08
        ORA C
        MOV C,A
REFLEX_COIL_1:
        INX H
        MOV A,M
        ORA A
        JZ REFLEX_COIL_2
        MVI A,#01
        ORA D
        MOV D,A
REFLEX_COIL_2:
        INX H
        MOV A,M
        ORA A
        JZ REFLEX_COIL_3
        MVI A,#02
        ORA D
        MOV D,A
REFLEX_COIL_3:
        INX H
        MOV A,M
        ORA A
        JZ REFLEX_COIL_4
        MVI A,#04
        ORA C
        MOV C,A
REFLEX_COIL_4:
        INX H
        MOV A,M
        ORA A
        JZ REFLEX_COIL_5
        MVI A,#08
        ORA D
        MOV D,A
REFLEX_COIL_5:
        INX H
        MOV A,M
        ORA A
        JZ READ_CUP_COILS
        MVI A,#10
        ORA D
        MOV D,A
READ_CUP_COILS:
; The five main cups use outputs 3, 21, 2, 0 and 1. The separate side bonus
; payout cup uses output 25 (port 8 bit 1).
        LXI H,CUP_COIL_TIMERS
        MOV A,M
        ORA A
        JZ CUP_COIL_2
        MVI A,#08
        ORA E
        MOV E,A
CUP_COIL_2:
        INX H
        MOV A,M
        ORA A
        JZ CUP_COIL_3
        MVI A,#20
        ORA D
        MOV D,A
CUP_COIL_3:
        INX H
        MOV A,M
        ORA A
        JZ CUP_COIL_4
        MVI A,#04
        ORA E
        MOV E,A
CUP_COIL_4:
        INX H
        MOV A,M
        ORA A
        JZ CUP_COIL_5
        MVI A,#01
        ORA E
        MOV E,A
CUP_COIL_5:
        INX H
        MOV A,M
        ORA A
        JZ SIDE_CUP_COIL
        MVI A,#02
        ORA E
        MOV E,A
SIDE_CUP_COIL:
        INX H
        MOV A,M
        ORA A
        JZ READ_FLIPPER_COILS
        MVI A,#02
        ORA B
        MOV B,A
READ_FLIPPER_COILS:
        LXI H,FLIPPER_COIL_TIMERS
        MOV A,M
        ORA A
        JZ LEFT_FLIPPER_COIL
        ANI #10
        JNZ RIGHT_FLIPPER_COIL_ON
        LDA FLIPPER_PWM_MASK
        ANI #10
        JZ LEFT_FLIPPER_COIL
RIGHT_FLIPPER_COIL_ON:
        MVI A,#10
        ORA C
        MOV C,A
LEFT_FLIPPER_COIL:
        INX H
        MOV A,M
        ORA A
        JZ READ_LAUNCHER_COIL
        ANI #10
        JNZ LEFT_FLIPPER_COIL_ON
        LDA FLIPPER_PWM_MASK
        ANI #20
        JZ READ_LAUNCHER_COIL
LEFT_FLIPPER_COIL_ON:
        MVI A,#20
        ORA C
        MOV C,A
READ_LAUNCHER_COIL:
        LDA LAUNCHER_COIL_TIMER
        ORA A
        JZ LOCAL_COILS_READY
        MVI A,#20
        ORA E
        MOV E,A
LOCAL_COILS_READY:
        MOV A,E
        CMA
        OUT #05
        MOV A,C
        CMA
        OUT #06
        MOV A,D
        CMA
        OUT #07
        MOV A,B
        CMA
        OUT #08
        POP B
        RET

; Add A to CRC-8 D, then send it as two observable reads while preserving the
; caller's HL, B, and original A value until the raw transmitter receives it.
SEND_BYTE:
        PUSH PSW
        CALL CRC_UPDATE
        POP PSW
        JMP SEND_RAW_BYTE

; Update CRC-8/ATM D with A, preserving B and H.  CRC-8 is linear, so the
; next value is CRC_TABLE[old_crc XOR input].  The original bit-at-a-time
; implementation cost roughly 400 cycles per protected byte; this lookup is
; deliberately placed on an aligned ROM page so L can be the table index.
; A remains scratch on return.
CRC_UPDATE:
        XRA D
        PUSH H
        LXI H,CRC_TABLE
        MOV L,A
        MOV A,M
        MOV D,A
        POP H
        RET

SEND_RAW_BYTE:
        PUSH H
        PUSH PSW
        ANI #f0
        RRC
        RRC
        RRC
        RRC
        ORI #c0
        MOV L,A
        MVI H,APERTURE_HI
        MOV A,M
        POP PSW
        POP H

        PUSH H
        ANI #0f
        ORI #d0
        MOV L,A
        MVI H,APERTURE_HI
        MOV A,M
        POP H
        RET

; Payload byte zero through 37 selects one lamp. Values outside that range
; clear all lamps. Outputs are one-hot in software and active-low on the board.
MANIFEST_LAMP_COMMAND:
        PUSH B
        PUSH D
        PUSH H

        LXI H,LOCAL_LAMP_BYTES
        MVI B,#05
        XRA A
CLEAR_LOCAL_LAMPS:
        MOV M,A
        INX H
        DCR B
        JNZ CLEAR_LOCAL_LAMPS

; The signed 43-byte frame appends five logical lamp-mask bytes after display.
; AY-aware game frames append a two-byte mask and zero to fourteen register
; values, making them 45 through 59 bytes long. Both layouts carry the lamp
; bitmap at the same offset.  Preserve the legacy one-hot selector for
; diagnostic and soak-test clients, and reject the unused 46-byte length.
        LDA LOCAL_LENGTH
        CPI DISPLAY_LAMP_BITMAP_COMMAND_LENGTH
        JZ VALIDATE_LAMP_BITMAP_SIGNATURE
        CPI AY_COMMAND_MIN_LENGTH
        JC LEGACY_ONE_HOT_LAMP
        CPI AY_COMMAND_MAX_PLUS_ONE
        JNC LEGACY_ONE_HOT_LAMP
VALIDATE_LAMP_BITMAP_SIGNATURE:
        LDA LOCAL_PAYLOAD+#01
        CPI #4d
        JNZ LEGACY_ONE_HOT_LAMP
        LDA LOCAL_PAYLOAD+#02
        CPI #50
        JNZ LEGACY_ONE_HOT_LAMP
        LXI H,LAMP_BITMAP_PAYLOAD
        LXI D,LOCAL_LAMP_BYTES
        MVI B,#05
COPY_LAMP_BITMAP:
        MOV A,M
        STAX D
        INX H
        INX D
        DCR B
        JNZ COPY_LAMP_BITMAP
        JMP OUTPUT_LOCAL_LAMPS

LEGACY_ONE_HOT_LAMP:
        LDA LOCAL_LENGTH
        ORA A
        JZ OUTPUT_LOCAL_LAMPS
        LDA LOCAL_PAYLOAD
        CPI #26
        JNC OUTPUT_LOCAL_LAMPS

        MOV E,A
        ANI #07
        MOV C,A
        ORA A
        MVI A,#01
        JZ LAMP_MASK_READY
BUILD_LAMP_MASK:
        RLC
        DCR C
        JNZ BUILD_LAMP_MASK
LAMP_MASK_READY:
        MOV D,A

        MOV A,E
        RRC
        RRC
        RRC
        ANI #07
        MOV E,A
        LXI H,LOCAL_LAMP_BYTES
        MOV A,L
        ADD E
        MOV L,A
        MOV M,D

OUTPUT_LOCAL_LAMPS:
        LXI H,LOCAL_LAMP_BYTES
        MOV A,M
        CMA
        OUT #00
        INX H
        MOV A,M
        CMA
        OUT #01
        INX H
        MOV A,M
        CMA
        OUT #02
        INX H
        MOV A,M
        CMA
        OUT #03
        INX H
        MOV A,M
        CMA
        OUT #04

        POP H
        POP D
        POP B
        RET

; Mechanism commands use a signed payload so a generic echo
; test cannot accidentally energize coils:
;   byte 0 lamp, bytes 1-2 "MP", byte 3 reflex-enable bit,
;   byte 4 cup bits 0-5, byte 5 launcher bit 0.
; The current basic form is eight bytes. The display form inserts a raw copy of
; the 32-byte motherboard display window followed by five lamp-mask bytes.
; The old pitch/duration fields are retired: aperture mode is AY-only.
; Cup and launcher requests are rising-edge, non-renewing bounded pulses.
MANIFEST_CONTROL_COMMANDS:
        PUSH B
        PUSH D
        PUSH H

        LDA LOCAL_LENGTH
        CPI LEGACY_CONTROL_LENGTH
        JZ VALIDATE_CONTROL_SIGNATURE
        CPI CONTROL_LENGTH
        JZ VALIDATE_CONTROL_SIGNATURE
        CPI LEGACY_DISPLAY_COMMAND_LENGTH
        JZ VALIDATE_CONTROL_SIGNATURE
        CPI DISPLAY_COMMAND_LENGTH
        JZ VALIDATE_CONTROL_SIGNATURE
        CPI DISPLAY_LAMP_BITMAP_COMMAND_LENGTH
        JZ VALIDATE_CONTROL_SIGNATURE
        CPI AY_COMMAND_MIN_LENGTH
        JC NO_CONTROL_COMMAND
        CPI AY_COMMAND_MAX_PLUS_ONE
        JNC NO_CONTROL_COMMAND
        JMP VALIDATE_CONTROL_SIGNATURE
VALIDATE_CONTROL_SIGNATURE:
        LDA LOCAL_PAYLOAD+#01
        CPI #4d
        JNZ NO_CONTROL_COMMAND
        LDA LOCAL_PAYLOAD+#02
        CPI #50
        JNZ NO_CONTROL_COMMAND
        LDA REFLEX_ENABLED
        STA REFLEX_PRECOMMAND
        LDA LOCAL_PAYLOAD+#03
        ANI #01
        STA REFLEX_ENABLED
; MSE=1 and M7.5=1 in both values. Bit zero masks RST 5.5 only when local
; reflexes are inhibited; RST 6.5 remains available for timing and controls.
        ORA A
        MVI A,#0d
        JZ STORE_REFLEX_INTERRUPT_MASK
        MVI A,#0c
STORE_REFLEX_INTERRUPT_MASK:
        SIM
        RIM
        ANI #01
        JZ CHECK_CUP_COMMAND
; Tilt/inhibit cancels active reflex pulses immediately, but deliberately does
; not disturb cup ejectors or other host-owned non-reflex mechanisms.
        LXI H,REFLEX_COIL_TIMERS
        MVI B,#06
        XRA A
CANCEL_REFLEX_TIMERS:
        MOV M,A
        INX H
        DCR B
        JNZ CANCEL_REFLEX_TIMERS
        STA FLIPPER_COIL_TIMERS
        STA FLIPPER_COIL_TIMERS+#01
        CALL WRITE_LOCAL_COILS

CHECK_CUP_COMMAND:
        JMP HAVE_CUP_COMMAND
NO_CONTROL_COMMAND:
        XRA A
        STA PREVIOUS_CUP_COMMAND
        STA PREVIOUS_LAUNCH_COMMAND
        JMP CONTROL_COMMAND_DONE

HAVE_CUP_COMMAND:
        LDA LOCAL_PAYLOAD+#04
        ANI #3f
        STA CUP_COMMAND_BYTE
        LXI H,PREVIOUS_CUP_COMMAND
        MOV B,M
        MOV M,A
        MOV A,B
        CMA
        MOV B,A
        LDA CUP_COMMAND_BYTE
        ANA B
        STA CUP_COMMAND_BYTE

        LXI H,CUP_COIL_TIMERS
        MVI B,#06
        MVI C,#01
START_CUP_TIMERS:
        LDA CUP_COMMAND_BYTE
        ANA C
        JZ NEXT_CUP_TIMER
        MOV A,M
        ORA A
        JNZ NEXT_CUP_TIMER
        MVI M,#09
NEXT_CUP_TIMER:
        INX H
        MOV A,C
        RLC
        MOV C,A
        DCR B
        JNZ START_CUP_TIMERS

        LDA LOCAL_PAYLOAD+#05
        ANI #01
        MOV C,A
        LDA PREVIOUS_LAUNCH_COMMAND
        MOV B,A
        MOV A,C
        STA PREVIOUS_LAUNCH_COMMAND
        MOV A,B
        CMA
        ANA C
        JZ CONTROL_COILS_READY
        LDA LAUNCHER_COIL_TIMER
        ORA A
        JNZ CONTROL_COILS_READY
        MVI A,#09
        STA LAUNCHER_COIL_TIMER
CONTROL_COILS_READY:
        CALL WRITE_LOCAL_COILS

CONTROL_COMMAND_DONE:
        POP H
        POP D
        POP B
        RET

; Copy the raw display payload directly into the motherboard's contiguous
; $23c0-$23df scan window. Most nibbles are 7448 hexadecimal digits. Bytes at
; offsets $0c, $16, and $1e also carry the ten score-panel LEDs; retaining the
; literal layout here lets the host-side mapper be refined experimentally.
MANIFEST_DISPLAY_COMMANDS:
        PUSH B
        PUSH D
        PUSH H

        LDA LOCAL_LENGTH
        CPI LEGACY_DISPLAY_COMMAND_LENGTH
        JZ VALIDATE_DISPLAY_SIGNATURE
        CPI DISPLAY_COMMAND_LENGTH
        JZ VALIDATE_DISPLAY_SIGNATURE
        CPI DISPLAY_LAMP_BITMAP_COMMAND_LENGTH
        JZ VALIDATE_DISPLAY_SIGNATURE
        CPI AY_COMMAND_MIN_LENGTH
        JC DISPLAY_COMMAND_DONE
        CPI AY_COMMAND_MAX_PLUS_ONE
        JNC DISPLAY_COMMAND_DONE
        JMP VALIDATE_DISPLAY_SIGNATURE
VALIDATE_DISPLAY_SIGNATURE:
        LDA LOCAL_PAYLOAD+#01
        CPI #4d
        JNZ DISPLAY_COMMAND_DONE
        LDA LOCAL_PAYLOAD+#02
        CPI #50
        JNZ DISPLAY_COMMAND_DONE

        LXI H,DISPLAY_PAYLOAD
        LXI D,#23c0
        MVI B,DISPLAY_BYTE_COUNT
COPY_DISPLAY_WINDOW:
        MOV A,M
        STAX D
        INX H
        INX D
        DCR B
        JNZ COPY_DISPLAY_WINDOW

DISPLAY_COMMAND_DONE:
        POP H
        POP D
        POP B
        RET

; AY commands contain a little-endian 14-bit dirty mask followed by one value
; for each set bit in R0-R13 order. They are either compact "AY"-prefixed
; sound-only frames or suffixes on the complete 45-byte game frame. Validate
; the variable length before touching the chip. R14/R15 are intentionally
; rejected because their general-purpose I/O is not connected.
MANIFEST_AY_COMMANDS:
        PUSH B
        PUSH D
        PUSH H

; Compact layout: "AY", mask low/high, packed values (4-18 bytes total).
        LDA LOCAL_LENGTH
        CPI #04
        JC AY_COMMAND_DONE
        CPI #13
        JNC CHECK_FULL_AY_COMMAND
        LDA LOCAL_PAYLOAD
        CPI #41
        JNZ CHECK_FULL_AY_COMMAND
        LDA LOCAL_PAYLOAD+#01
        CPI #59
        JNZ AY_COMMAND_DONE
        LXI H,LOCAL_PAYLOAD+#02
        MVI C,#04
        JMP VALIDATE_AY_MASK

; Full layout: 43-byte game frame, mask low/high, packed values.
CHECK_FULL_AY_COMMAND:
        LDA LOCAL_LENGTH
        CPI AY_COMMAND_MIN_LENGTH
        JC AY_COMMAND_DONE
        CPI AY_COMMAND_MAX_PLUS_ONE
        JNC AY_COMMAND_DONE
        LDA LOCAL_PAYLOAD+#01
        CPI #4d
        JNZ AY_COMMAND_DONE
        LDA LOCAL_PAYLOAD+#02
        CPI #50
        JNZ AY_COMMAND_DONE
        LXI H,AY_MASK_PAYLOAD
        MVI C,AY_COMMAND_MIN_LENGTH

; Verify the high two mask bits are clear and that the payload contains exactly
; one value per dirty bit. This prevents a valid-CRC but malformed command from
; consuming bytes beyond the received frame.
VALIDATE_AY_MASK:
        MOV A,M
        MOV E,A
        INX H
        MOV A,M
        MOV D,A
        ANI #c0
        JNZ AY_COMMAND_DONE
        INX H
        LDA LOCAL_LENGTH
        SUB C
        MOV C,A
        MVI B,#0e
COUNT_AY_VALUES:
        MOV A,E
        ANI #01
        JZ SHIFT_AY_COUNT_MASK
        DCR C
        JM AY_COMMAND_DONE
SHIFT_AY_COUNT_MASK:
        MOV A,D
        ORA A
        RAR
        MOV D,A
        MOV A,E
        RAR
        MOV E,A
        DCR B
        JNZ COUNT_AY_VALUES
        MOV A,C
        ORA A
        JNZ AY_COMMAND_DONE

; H still points at the packed values. Step back over the two-byte mask to
; reload it for the write pass, then restore H to the first value.
        DCX H
        DCX H
        MOV A,M
        MOV E,A
        INX H
        MOV A,M
        MOV D,A
        INX H
        MVI C,#00
        MVI B,#0e
; Port $09 is a required trigger for the shared audio path. Bracket each
; nonempty AY transaction with its observed legacy gate sequence.
        MOV A,E
        ORA D
        JZ AY_COMMAND_DONE
        MVI A,#ff
        OUT #09
WRITE_AY_REGISTERS:
        MOV A,E
        ANI #01
        JZ SHIFT_AY_WRITE_MASK
        MOV A,C
        CALL AY_SELECT
        MOV A,M
        CALL AY_WRITE
        INX H
SHIFT_AY_WRITE_MASK:
        MOV A,D
        ORA A
        RAR
        MOV D,A
        MOV A,E
        RAR
        MOV E,A
        INR C
        DCR B
        JNZ WRITE_AY_REGISTERS
; Return the shared path to its quieter usable steady state after the trigger.
        MVI A,#12
        OUT #09
AY_COMMAND_DONE:
        POP H
        POP D
        POP B
        RET

; Desired AY bytes are complemented because the motherboard inverts the data
; bus between the 8085 and the sound chip.
AY_SELECT:
        CMA
        OUT #0b
        RET

AY_WRITE:
        CMA
        OUT #0c
        RET

INITIALIZE_AY:
; Keep the still-installed legacy 566 at its observed silent pitch.  The AY
; shares its downstream audio path, and port-9 gate writes must not revive a
; stale 566 tone before the host sends its first AY transaction.
        MVI A,#ff
        OUT #0a
; Disable all tone/noise sources and clear fixed/envelope volume on A/B/C.
        MVI A,#07
        CALL AY_SELECT
        MVI A,#3f
        CALL AY_WRITE
        MVI B,#08
CLEAR_AY_VOLUMES:
        MOV A,B
        CALL AY_SELECT
        XRA A
        CALL AY_WRITE
        INR B
        MOV A,B
        CPI #0b
        JNZ CLEAR_AY_VOLUMES
; $12 is the measured quieter usable shared audio-path mode. The transaction
; handler reasserts it after each required port-$09 trigger.
        MVI A,#12
        OUT #09
        RET

; Each raw DMA byte's $10 bit is high when its inductive contact is open.
; Retain any closure of the eight 500-point rollovers and the five standups
; until MERGE_SENSITIVE_SWITCH_SHADOW consumes the latch at host-response
; time.  A shadow byte begins at $10 and is only ever ANDed with a raw byte,
; so it remains exactly $10 (never closed) or $00 (seen closed).  That means
; the shadow itself masks all irrelevant DMA bits: no explicit ANI is needed.
; Preserve BC because C owns the mailbox sequence in POLL_HOST.
LATCH_SENSITIVE_SWITCHES:
        PUSH B
; rollovers: c20, c10, c11, c13, c14, c12, c17, c18
        LXI H,SENSITIVE_SWITCH_SHADOW+#00
        LDA #23f3
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#01
        LDA #23e9
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#02
        LDA #23ea
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#03
        LDA #23ec
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#04
        LDA #23ed
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#05
        LDA #23eb
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#06
        LDA #23f0
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#07
        LDA #23f1
        ANA M
        MOV M,A
; standups: c29, c27, c22, c23, c24
        LXI H,SENSITIVE_SWITCH_SHADOW+#08
        LDA #23fc
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#09
        LDA #23fa
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#0a
        LDA #23f5
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#0b
        LDA #23f6
        ANA M
        MOV M,A
        LXI H,SENSITIVE_SWITCH_SHADOW+#0c
        LDA #23f7
        ANA M
        MOV M,A
        POP B
        RET

; Fold selected per-frame closures into LOCAL_SWITCH_DMA.  The output's packed
; bit n represents contact n closed.  Shadow zero means that contact closed at
; least once since the preceding accepted host transaction.  Reset every entry
; to $10 immediately after consuming it; interrupts are already disabled for
; this coherent response capture.
MERGE_SENSITIVE_SWITCH_SHADOW:
; rollover c20 -> packed byte 2, bit 3; event bit 0
        LDA SENSITIVE_SWITCH_SHADOW+#00
        ORA A
        JNZ MERGE_ROLLOVER_0_CLEAR
        LDA LOCAL_SWITCH_DMA+#02
        ORI #08
        STA LOCAL_SWITCH_DMA+#02
        LDA LOCAL_SWITCH_5
        ORI #01
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_0_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#00
; rollover c10 -> packed byte 1, bit 1; event bit 1
        LDA SENSITIVE_SWITCH_SHADOW+#01
        ORA A
        JNZ MERGE_ROLLOVER_1_CLEAR
        LDA LOCAL_SWITCH_DMA+#01
        ORI #02
        STA LOCAL_SWITCH_DMA+#01
        LDA LOCAL_SWITCH_5
        ORI #02
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_1_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#01
; rollover c11 -> packed byte 1, bit 2; event bit 2
        LDA SENSITIVE_SWITCH_SHADOW+#02
        ORA A
        JNZ MERGE_ROLLOVER_2_CLEAR
        LDA LOCAL_SWITCH_DMA+#01
        ORI #04
        STA LOCAL_SWITCH_DMA+#01
        LDA LOCAL_SWITCH_5
        ORI #04
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_2_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#02
; rollover c13 -> packed byte 1, bit 4; event bit 3
        LDA SENSITIVE_SWITCH_SHADOW+#03
        ORA A
        JNZ MERGE_ROLLOVER_3_CLEAR
        LDA LOCAL_SWITCH_DMA+#01
        ORI #10
        STA LOCAL_SWITCH_DMA+#01
        LDA LOCAL_SWITCH_5
        ORI #08
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_3_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#03
; rollover c14 -> packed byte 1, bit 5; event bit 4
        LDA SENSITIVE_SWITCH_SHADOW+#04
        ORA A
        JNZ MERGE_ROLLOVER_4_CLEAR
        LDA LOCAL_SWITCH_DMA+#01
        ORI #20
        STA LOCAL_SWITCH_DMA+#01
        LDA LOCAL_SWITCH_5
        ORI #10
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_4_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#04
; rollover c12 -> packed byte 1, bit 3; event bit 5
        LDA SENSITIVE_SWITCH_SHADOW+#05
        ORA A
        JNZ MERGE_ROLLOVER_5_CLEAR
        LDA LOCAL_SWITCH_DMA+#01
        ORI #08
        STA LOCAL_SWITCH_DMA+#01
        LDA LOCAL_SWITCH_5
        ORI #20
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_5_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#05
; rollover c17 -> packed byte 2, bit 0; event bit 6
        LDA SENSITIVE_SWITCH_SHADOW+#06
        ORA A
        JNZ MERGE_ROLLOVER_6_CLEAR
        LDA LOCAL_SWITCH_DMA+#02
        ORI #01
        STA LOCAL_SWITCH_DMA+#02
        LDA LOCAL_SWITCH_5
        ORI #40
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_6_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#06
; rollover c18 -> packed byte 2, bit 1; event bit 7
        LDA SENSITIVE_SWITCH_SHADOW+#07
        ORA A
        JNZ MERGE_ROLLOVER_7_CLEAR
        LDA LOCAL_SWITCH_DMA+#02
        ORI #02
        STA LOCAL_SWITCH_DMA+#02
        LDA LOCAL_SWITCH_5
        ORI #80
        STA LOCAL_SWITCH_5
MERGE_ROLLOVER_7_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#07
; standup c29 -> packed byte 3, bit 4
        LDA SENSITIVE_SWITCH_SHADOW+#08
        ORA A
        JNZ MERGE_STANDUP_0_CLEAR
        LDA LOCAL_SWITCH_DMA+#03
        ORI #10
        STA LOCAL_SWITCH_DMA+#03
MERGE_STANDUP_0_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#08
; standup c27 -> packed byte 3, bit 2
        LDA SENSITIVE_SWITCH_SHADOW+#09
        ORA A
        JNZ MERGE_STANDUP_1_CLEAR
        LDA LOCAL_SWITCH_DMA+#03
        ORI #04
        STA LOCAL_SWITCH_DMA+#03
MERGE_STANDUP_1_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#09
; standup c22 -> packed byte 2, bit 5
        LDA SENSITIVE_SWITCH_SHADOW+#0a
        ORA A
        JNZ MERGE_STANDUP_2_CLEAR
        LDA LOCAL_SWITCH_DMA+#02
        ORI #20
        STA LOCAL_SWITCH_DMA+#02
MERGE_STANDUP_2_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#0a
; standup c23 -> packed byte 2, bit 6
        LDA SENSITIVE_SWITCH_SHADOW+#0b
        ORA A
        JNZ MERGE_STANDUP_3_CLEAR
        LDA LOCAL_SWITCH_DMA+#02
        ORI #40
        STA LOCAL_SWITCH_DMA+#02
MERGE_STANDUP_3_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#0b
; standup c24 -> packed byte 2, bit 7
        LDA SENSITIVE_SWITCH_SHADOW+#0c
        ORA A
        JNZ MERGE_STANDUP_4_CLEAR
        LDA LOCAL_SWITCH_DMA+#02
        ORI #80
        STA LOCAL_SWITCH_DMA+#02
MERGE_STANDUP_4_CLEAR:
        MVI A,#10
        STA SENSITIVE_SWITCH_SHADOW+#0c
        RET

; CRC-8/ATM table: entry n is the result of shifting byte n through the
; x^8 + x^2 + x + 1 polynomial.  CRC_TABLE starts at $0d00 intentionally;
; CRC_UPDATE replaces only L after loading the table page into HL.
        ORG #0d00
CRC_TABLE:
        DB #00,#07,#0e,#09,#1c,#1b,#12,#15,#38,#3f,#36,#31,#24,#23,#2a,#2d
        DB #70,#77,#7e,#79,#6c,#6b,#62,#65,#48,#4f,#46,#41,#54,#53,#5a,#5d
        DB #e0,#e7,#ee,#e9,#fc,#fb,#f2,#f5,#d8,#df,#d6,#d1,#c4,#c3,#ca,#cd
        DB #90,#97,#9e,#99,#8c,#8b,#82,#85,#a8,#af,#a6,#a1,#b4,#b3,#ba,#bd
        DB #c7,#c0,#c9,#ce,#db,#dc,#d5,#d2,#ff,#f8,#f1,#f6,#e3,#e4,#ed,#ea
        DB #b7,#b0,#b9,#be,#ab,#ac,#a5,#a2,#8f,#88,#81,#86,#93,#94,#9d,#9a
        DB #27,#20,#29,#2e,#3b,#3c,#35,#32,#1f,#18,#11,#16,#03,#04,#0d,#0a
        DB #57,#50,#59,#5e,#4b,#4c,#45,#42,#6f,#68,#61,#66,#73,#74,#7d,#7a
        DB #89,#8e,#87,#80,#95,#92,#9b,#9c,#b1,#b6,#bf,#b8,#ad,#aa,#a3,#a4
        DB #f9,#fe,#f7,#f0,#e5,#e2,#eb,#ec,#c1,#c6,#cf,#c8,#dd,#da,#d3,#d4
        DB #69,#6e,#67,#60,#75,#72,#7b,#7c,#51,#56,#5f,#58,#4d,#4a,#43,#44
        DB #19,#1e,#17,#10,#05,#02,#0b,#0c,#21,#26,#2f,#28,#3d,#3a,#33,#34
        DB #4e,#49,#40,#47,#52,#55,#5c,#5b,#76,#71,#78,#7f,#6a,#6d,#64,#63
        DB #3e,#39,#30,#37,#22,#25,#2c,#2b,#06,#01,#08,#0f,#1a,#1d,#14,#13
        DB #ae,#a9,#a0,#a7,#b2,#b5,#bc,#bb,#96,#91,#98,#9f,#8a,#8d,#84,#83
        DB #de,#d9,#d0,#d7,#c2,#c5,#cc,#cb,#e6,#e1,#e8,#ef,#fa,#fd,#f4,#f3

        ORG #2000

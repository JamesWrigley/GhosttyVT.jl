"""
    GhosttyVT

Julia interface to [libghostty-vt](https://lib.ghostty.org), the terminal
emulation library from Ghostty. A [`Terminal`](@ref) consumes the bytes a
program writes (escape sequences included) and keeps the resulting screen,
scrollback, cursor and modes, which can be read back cell by cell or formatted
as plain text, VT sequences or HTML.

The complete C API is available, unwrapped, in the `GhosttyVT.LibGhosttyVT`
submodule.
"""
module GhosttyVT

include("LibGhosttyVT.jl")
using .LibGhosttyVT: LibGhosttyVT
const L = LibGhosttyVT

export Terminal, Cell, Style, RGB, cursor, cursor_visible, mode, title, pwd, active_screen,
       nrows, cells, format, encode, reset!, set_colors!,
       encode_focus, encode_paste, mouse_tracking, encode_mouse, select!, clear_selection!, selected_text,
       on_write_pty!, on_bell!, on_render_hold!, on_title_changed!, on_clipboard_write!, on_semantic_prompt!

struct GhosttyError <: Exception
    func::Symbol
    result::L.GhosttyResult
end
Base.showerror(io::IO, e::GhosttyError) = print(io, "GhosttyError: ", e.func, " returned ", e.result)

check(result, func::Symbol) = result == L.GHOSTTY_SUCCESS ? nothing : throw(GhosttyError(func, result))

############
# Terminal #
############

"""
    Terminal(cols = 80, rows = 24; scrollback_bytes = typemax(Int), scrollback_lines = typemax(Int),
             linefeed = false, palette = nothing, foreground = nothing, background = nothing,
             cursor_color = nothing) <: IO

A terminal emulator. Write the output of a program to it with `write` or
`print`; escape sequences are interpreted, not stored.

Scrollback is unlimited by default. `scrollback_bytes` and `scrollback_lines`
limit it, whichever is reached first; history is dropped a page (a few
hundred KB) at a time, so slightly more is kept than asked for.

The default colors can be set as described in [`set_colors!`](@ref).

A terminal moves to the start of the next line only on `"\r\n"`, which a PTY
produces from the program's `"\n"`. For output captured without a PTY, pass
`linefeed = true` (ANSI linefeed mode) to treat a bare `"\n"` the same way.

Not thread-safe: use a terminal from one task at a time.
"""
mutable struct Terminal <: IO
    ptr::L.GhosttyTerminal
    callbacks::Dict{Symbol, Any}
    # An exception thrown by a callback, rethrown once control is back in Julia.
    callback_error::Any
    key_encoder::L.GhosttyKeyEncoder
    key_event::L.GhosttyKeyEvent
    mouse_encoder::L.GhosttyMouseEncoder
    mouse_event::L.GhosttyMouseEvent
    gesture::L.GhosttySelectionGesture
end

function Terminal(cols::Integer = 80, rows::Integer = 24; scrollback_bytes::Integer = typemax(Int),
                  scrollback_lines::Integer = typemax(Int), linefeed::Bool = false, palette = nothing,
                  foreground = nothing, background = nothing, cursor_color = nothing)
    ptr = Ref{L.GhosttyTerminal}(C_NULL)
    check(L.ghostty_terminal_new(C_NULL, ptr, cols, rows), :ghostty_terminal_new)
    t = Terminal(ptr[], Dict{Symbol, Any}(), nothing, C_NULL, C_NULL, C_NULL, C_NULL, C_NULL)
    finalizer(close, t)
    setopt!(t, L.GHOSTTY_TERMINAL_OPT_USERDATA, pointer_from_objref(t))
    # typemax(Int) means no limit, which libghostty spells SIZE_MAX.
    limit(n) = Ref{Csize_t}(n >= typemax(Int) ? typemax(Csize_t) : n)
    setopt!(t, L.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, limit(scrollback_bytes))
    setopt!(t, L.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, limit(scrollback_lines))
    set_colors!(t; palette, foreground, background, cursor = cursor_color)
    linefeed && write(t, "\e[20h")
    return t
end

ghostty_rgb(c) = L.GhosttyColorRgb(c.r, c.g, c.b)

"""
    set_colors!(t::Terminal; palette = nothing, foreground = nothing, background = nothing, cursor = nothing)

Set the terminal's default colors, the ones used until the program changes
them with escape sequences. `palette` is a vector of up to 256 [`RGB`](@ref)
colors that replace the start of the built-in palette (so 16 colors replace
just the ANSI colors); `foreground`, `background` and `cursor` are `RGB`s.
Colors given as `nothing` are left unchanged.
"""
function set_colors!(t::Terminal; palette = nothing, foreground = nothing, background = nothing, cursor = nothing)
    if !isnothing(palette)
        if length(palette) > 256
            throw(ArgumentError("a palette has at most 256 colors, got $(length(palette))"))
        end
        colors = collect(getdata(t, L.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, NTuple{256, L.GhosttyColorRgb}))
        colors[1:length(palette)] .= ghostty_rgb.(palette)
        setopt!(t, L.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, Ref(NTuple{256, L.GhosttyColorRgb}(colors)))
    end
    for (color, opt) in ((foreground, L.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND),
                         (background, L.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND),
                         (cursor, L.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR))
        if !isnothing(color)
            setopt!(t, opt, Ref(ghostty_rgb(color)))
        end
    end
    return t
end

function Base.close(t::Terminal)
    t.key_event == C_NULL || L.ghostty_key_event_free(t.key_event)
    t.key_encoder == C_NULL || L.ghostty_key_encoder_free(t.key_encoder)
    t.mouse_event == C_NULL || L.ghostty_mouse_event_free(t.mouse_event)
    t.mouse_encoder == C_NULL || L.ghostty_mouse_encoder_free(t.mouse_encoder)
    t.gesture == C_NULL || L.ghostty_selection_gesture_free(t.gesture, t.ptr)
    t.ptr == C_NULL || L.ghostty_terminal_free(t.ptr)
    t.ptr = t.key_event = t.key_encoder = t.mouse_event = t.mouse_encoder = t.gesture = C_NULL
    return nothing
end
Base.isopen(t::Terminal) = t.ptr != C_NULL
handle(t::Terminal) = isopen(t) ? t.ptr : throw(ArgumentError("terminal is closed"))

function setopt!(t::Terminal, opt, value)
    GC.@preserve value check(L.ghostty_terminal_set(handle(t), opt, value isa Ref ? Base.unsafe_convert(Ptr{Cvoid}, value) : Ptr{Cvoid}(value)),
                              :ghostty_terminal_set)
end

function getdata(t::Terminal, key, ::Type{T}) where {T}
    out = Ref{T}()
    check(L.ghostty_terminal_get(handle(t), key, out), :ghostty_terminal_get)
    return out[]
end

function rethrow_callback_error(t::Terminal)
    err = t.callback_error
    if err !== nothing
        t.callback_error = nothing
        throw(err)
    end
end

function Base.unsafe_write(t::Terminal, p::Ptr{UInt8}, n::UInt)
    L.ghostty_terminal_vt_write(handle(t), p, n)
    rethrow_callback_error(t)
    return Int(n)
end
Base.write(t::Terminal, b::UInt8) = (r = Ref(b); GC.@preserve r unsafe_write(t, Base.unsafe_convert(Ptr{UInt8}, r), UInt(1)))

"""
    resize!(t::Terminal, cols, rows)

Resize the terminal, reflowing wrapped lines.
"""
function Base.resize!(t::Terminal, cols::Integer, rows::Integer)
    check(L.ghostty_terminal_resize(handle(t), cols, rows, 0, 0), :ghostty_terminal_resize)
    return t
end

"""
    reset!(t::Terminal)

Full reset (RIS): clears the screen, scrollback and modes.
"""
reset!(t::Terminal) = (L.ghostty_terminal_reset(handle(t)); t)

"""
    size(t::Terminal) -> (rows, cols)

Size of the active area.
"""
Base.size(t::Terminal) = (Int(getdata(t, L.GHOSTTY_TERMINAL_DATA_ROWS, UInt16)), Int(getdata(t, L.GHOSTTY_TERMINAL_DATA_COLS, UInt16)))
Base.displaysize(t::Terminal) = size(t)

"""
    nrows(t::Terminal; scrollback = false)

Number of rows in the active area, or including scrollback.
"""
nrows(t::Terminal; scrollback::Bool = false) =
    scrollback ? Int(getdata(t, L.GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, Csize_t)) : size(t)[1]

"""
    cursor(t::Terminal) -> (row, col)

1-based cursor position in the active area.
"""
cursor(t::Terminal) = (Int(getdata(t, L.GHOSTTY_TERMINAL_DATA_CURSOR_Y, UInt16)) + 1,
                       Int(getdata(t, L.GHOSTTY_TERMINAL_DATA_CURSOR_X, UInt16)) + 1)

cursor_visible(t::Terminal) = getdata(t, L.GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, Bool)

"""
    active_screen(t::Terminal) -> :primary or :alternate
"""
active_screen(t::Terminal) =
    getdata(t, L.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, L.GhosttyTerminalScreen) == L.GHOSTTY_TERMINAL_SCREEN_ALTERNATE ?
        :alternate : :primary

# Empty strings may come back as NULL.
cstring(ptr, len) = len == 0 ? "" : unsafe_string(ptr, len)
getstring(t::Terminal, key) = (s = getdata(t, key, L.GhosttyString); cstring(s.ptr, s.len))

"""
    title(t::Terminal)

Window title set by the program (OSC 0/2), or `""`.
"""
title(t::Terminal) = getstring(t, L.GHOSTTY_TERMINAL_DATA_TITLE)

"""
    pwd(t::Terminal)

Working directory reported by the program (OSC 7), or `""`.
"""
Base.pwd(t::Terminal) = getstring(t, L.GHOSTTY_TERMINAL_DATA_PWD)

#########
# Modes #
#########

const MODES = Dict{Symbol, L.GhosttyMode}(
    Symbol(lowercase(chopprefix(string(name), "GHOSTTY_MODE_"))) => getfield(L, name)
    for name in names(L) if startswith(string(name), "GHOSTTY_MODE_") && getfield(L, name) isa L.GhosttyMode)

"""
    mode(t::Terminal, name::Symbol)
    mode(t::Terminal, number::Integer; ansi = false)

Whether a terminal mode is set. `name` is one of `keys(GhosttyVT.MODES)`, e.g.
`:bracketed_paste`, `:cursor_visible` or `:alt_screen`; `number` is a DEC
private mode number (or an ANSI mode number with `ansi = true`).
"""
mode(t::Terminal, name::Symbol) = getmode(t, get(() -> throw(ArgumentError("unknown mode $name")), MODES, name))
mode(t::Terminal, number::Integer; ansi::Bool = false) = getmode(t, L.ghostty_mode_new(number, ansi))

function getmode(t::Terminal, m::L.GhosttyMode)
    cfg = Ref(L.GhosttyTerminalModeConfig(m, false))
    check(L.ghostty_terminal_get(handle(t), L.GHOSTTY_TERMINAL_DATA_MODE, cfg), :ghostty_terminal_get)
    return cfg[].value
end

##########
# Styles #
##########

struct RGB
    r::UInt8
    g::UInt8
    b::UInt8
end

"""
    Style

Cell attributes. Colors are `nothing` (the terminal default), a palette index
(`UInt8`) or an [`RGB`](@ref). `underline` is one of `:none`, `:single`,
`:double`, `:curly`, `:dotted` and `:dashed`.
"""
struct Style
    fg::Union{Nothing, UInt8, RGB}
    bg::Union{Nothing, UInt8, RGB}
    underline_color::Union{Nothing, UInt8, RGB}
    bold::Bool
    italic::Bool
    faint::Bool
    blink::Bool
    inverse::Bool
    invisible::Bool
    strikethrough::Bool
    overline::Bool
    underline::Symbol
end

const UNDERLINES = (:none, :single, :double, :curly, :dotted, :dashed)

function decode_color(b::NTuple{16, UInt8}, off::Int)
    tag = b[off + 1]
    tag == UInt8(L.GHOSTTY_STYLE_COLOR_PALETTE) && return b[off + 2]
    tag == UInt8(L.GHOSTTY_STYLE_COLOR_RGB) && return RGB(b[off + 2], b[off + 3], b[off + 4])
    return nothing
end

function Style(s::L.GhosttyStyle)
    b = getfield(s, :data)
    flags = UInt16(b[13]) | UInt16(b[14]) << 8
    f(flag) = flags & flag != 0
    ul = (flags >> 8) & 0x7
    Style(decode_color(b, 0), decode_color(b, 4), decode_color(b, 8),
          f(L.GHOSTTY_STYLE_FLAG_BOLD), f(L.GHOSTTY_STYLE_FLAG_ITALIC), f(L.GHOSTTY_STYLE_FLAG_FAINT),
          f(L.GHOSTTY_STYLE_FLAG_BLINK), f(L.GHOSTTY_STYLE_FLAG_INVERSE), f(L.GHOSTTY_STYLE_FLAG_INVISIBLE),
          f(L.GHOSTTY_STYLE_FLAG_STRIKETHROUGH), f(L.GHOSTTY_STYLE_FLAG_OVERLINE),
          ul < length(UNDERLINES) ? UNDERLINES[ul + 1] : :single)
end

const DEFAULT_STYLE = Style(L.GhosttyStyle(ntuple(_ -> 0x00, 16)))
Style() = DEFAULT_STYLE

#########
# Cells #
#########

"""
    Cell

One grid cell. `text` is the grapheme cluster drawn in the cell (`""` when
empty), `width` is 1, 2 for the leading half of a wide character, or 0 for the
spacer cell that follows a wide character (or ends a row before one that
wrapped). `hyperlink` is the OSC 8 URI, or `""`.
"""
struct Cell
    text::String
    width::Int8
    style::Style
    hyperlink::String
end

function gridref(t::Terminal, tag, row::Integer, col::Integer)
    pt = Ref(L.GhosttyPoint(ntuple(_ -> 0x00, 24)))
    GC.@preserve pt begin
        p = Base.unsafe_convert(Ptr{L.GhosttyPoint}, pt)
        p.tag = tag
        p.value.coordinate = L.GhosttyPointCoordinate(col - 1, row - 1)
    end
    ref = Ref(L.GhosttyGridRef(C_NULL, 0, 0))
    check(L.ghostty_terminal_grid_ref(handle(t), pt[], ref), :ghostty_terminal_grid_ref)
    return ref
end

function cellget(cell::L.GhosttyCell, key, ::Type{T}) where {T}
    out = Ref{T}()
    check(L.ghostty_cell_get(cell, key, out), :ghostty_cell_get)
    return out[]
end

function graphemes(ref)
    buf = Vector{UInt32}(undef, 4)
    n = Ref{Csize_t}(0)
    while true
        r = L.ghostty_grid_ref_graphemes(ref, buf, length(buf), n)
        r == L.GHOSTTY_SUCCESS && return String(map(Char, view(buf, 1:n[])))
        r == L.GHOSTTY_OUT_OF_SPACE || check(r, :ghostty_grid_ref_graphemes)
        resize!(buf, n[])
    end
end

function hyperlink(ref)
    n = Ref{Csize_t}(0)
    r = L.ghostty_grid_ref_hyperlink_uri(ref, C_NULL, 0, n)
    r == L.GHOSTTY_SUCCESS && n[] == 0 && return ""
    buf = Vector{UInt8}(undef, n[])
    check(L.ghostty_grid_ref_hyperlink_uri(ref, buf, length(buf), n), :ghostty_grid_ref_hyperlink_uri)
    return String(buf)
end

function Cell(ref)
    c = Ref{L.GhosttyCell}(0)
    check(L.ghostty_grid_ref_cell(ref, c), :ghostty_grid_ref_cell)
    cell = c[]
    wide = cellget(cell, L.GHOSTTY_CELL_DATA_WIDE, L.GhosttyCellWide)
    width = wide == L.GHOSTTY_CELL_WIDE_WIDE ? 2 : wide == L.GHOSTTY_CELL_WIDE_NARROW ? 1 : 0
    text = cellget(cell, L.GHOSTTY_CELL_DATA_HAS_TEXT, Bool) ? graphemes(ref) : ""
    style = Ref(L.GhosttyStyle(ntuple(_ -> 0x00, 16)))
    check(L.ghostty_grid_ref_style(ref, style), :ghostty_grid_ref_style)
    link = cellget(cell, L.GHOSTTY_CELL_DATA_HAS_HYPERLINK, Bool) ? hyperlink(ref) : ""
    return Cell(text, width, Style(style[]), link)
end

screen_tag(scrollback::Bool) = scrollback ? L.GHOSTTY_POINT_TAG_SCREEN : L.GHOSTTY_POINT_TAG_ACTIVE

"""
    t[row, col] -> Cell

The cell at a 1-based position in the active area.
"""
Base.getindex(t::Terminal, row::Integer, col::Integer) = Cell(gridref(t, L.GHOSTTY_POINT_TAG_ACTIVE, row, col))

"""
    cells(t::Terminal, row; scrollback = false) -> Vector{Cell}

All cells of a row. With `scrollback = true`, `row` counts from the oldest
scrollback row instead of the top of the active area.
"""
cells(t::Terminal, row::Integer; scrollback::Bool = false) =
    [Cell(gridref(t, screen_tag(scrollback), row, col)) for col in 1:size(t)[2]]

"""
    cells(t::Terminal; scrollback = false) -> Vector{Vector{Cell}}

All rows of the active area, or of the whole screen including scrollback.
"""
cells(t::Terminal; scrollback::Bool = false) = [cells(t, row; scrollback) for row in 1:nrows(t; scrollback)]

##############
# Formatting #
##############

const FORMATS = (plain = L.GHOSTTY_FORMATTER_FORMAT_PLAIN, vt = L.GHOSTTY_FORMATTER_FORMAT_VT,
                 html = L.GHOSTTY_FORMATTER_FORMAT_HTML)

"""
    format(t::Terminal, as::Symbol = :plain; unwrap = false, trim = true, extras = true, selection = false) -> String

The screen including scrollback as `:plain` text, `:vt` (text with escape
sequences that reproduce the styles) or `:html`. `unwrap` joins lines that
were wrapped because they were too long; `trim` removes trailing spaces.

With `selection = true` only the selected text is formatted (`""` if nothing
is selected); see also [`selected_text`](@ref).

With `extras = true`, `:vt` and `:html` output also carry terminal state such
as the color palette, which for HTML is a `<style>` block defining
`--vt-palette-0` to `--vt-palette-255` on `:root`. Pass `extras = false` when
embedding the HTML in a page that defines those variables itself.
"""
function format(t::Terminal, as::Symbol = :plain; unwrap::Bool = false, trim::Bool = true, extras::Bool = true,
                selection::Bool = false)
    fmt = get(() -> throw(ArgumentError("format must be one of $(keys(FORMATS))")), FORMATS, as)
    f = Ref{L.GhosttyFormatter}(C_NULL)
    check(L.ghostty_formatter_terminal_new(C_NULL, f, handle(t)), :ghostty_formatter_terminal_new)
    try
        for (opt, val) in ((L.GHOSTTY_FORMATTER_OPT_EMIT, Ref(fmt)), (L.GHOSTTY_FORMATTER_OPT_UNWRAP, Ref(unwrap)),
                           (L.GHOSTTY_FORMATTER_OPT_TRIM, Ref(trim)))
            check(L.ghostty_formatter_set(f[], opt, val), :ghostty_formatter_set)
        end
        extras || check(L.ghostty_formatter_set(f[], L.GHOSTTY_FORMATTER_OPT_EXTRAS, Ref{L.GhosttyFormatterExtras}(0)),
                        :ghostty_formatter_set)
        if selection
            sel = Ref{L.GhosttySelection}()
            r = L.ghostty_terminal_get(handle(t), L.GHOSTTY_TERMINAL_DATA_SELECTION, sel)
            if r == L.GHOSTTY_NO_VALUE
                return ""
            end
            check(r, :ghostty_terminal_get)
            check(L.ghostty_formatter_set(f[], L.GHOSTTY_FORMATTER_OPT_SELECTION, sel), :ghostty_formatter_set)
        end
        ptr, len = Ref{Ptr{UInt8}}(C_NULL), Ref{Csize_t}(0)
        check(L.ghostty_formatter_format_alloc(f[], C_NULL, ptr, len), :ghostty_formatter_format_alloc)
        s = cstring(ptr[], len[])
        ptr[] == C_NULL || L.ghostty_free(C_NULL, ptr[], len[])
        return s
    finally
        L.ghostty_formatter_free(f[])
    end
end

function Base.show(io::IO, t::Terminal)
    print(io, "Terminal(")
    isopen(t) ? print(io, join(reverse(size(t)), "×"), ", cursor at ", cursor(t)) : print(io, "closed")
    print(io, ")")
end
Base.show(io::IO, ::MIME"text/plain", t::Terminal) = (show(io, t); isopen(t) && print(io, ":\n", format(t)))
Base.show(io::IO, ::MIME"text/html", t::Terminal) = print(io, format(t, :html))

#############
# Callbacks #
#############

terminal_from(userdata::Ptr{Cvoid}) = unsafe_pointer_to_objref(userdata)::Terminal

# Callbacks run inside libghostty; an exception must not unwind through it.
function run_callback(t::Terminal, name::Symbol, args...)
    f = get(t.callbacks, name, nothing)
    f === nothing && return
    try
        f(args...)
    catch err
        t.callback_error === nothing && (t.callback_error = CapturedException(err, catch_backtrace()))
    end
    return
end

function c_write_pty(::L.GhosttyTerminal, ud::Ptr{Cvoid}, data::Ptr{UInt8}, len::Csize_t)
    run_callback(terminal_from(ud), :write_pty, cstring(data, len))
    return nothing
end
c_bell(::L.GhosttyTerminal, ud::Ptr{Cvoid}) = (run_callback(terminal_from(ud), :bell); nothing)
c_render_hold(::L.GhosttyTerminal, ud::Ptr{Cvoid}, held::Bool) = (run_callback(terminal_from(ud), :render_hold, held); nothing)
c_title_changed(::L.GhosttyTerminal, ud::Ptr{Cvoid}) = (t = terminal_from(ud); run_callback(t, :title_changed, title(t)); nothing)

const CLIPBOARD_LOCATIONS = Dict(L.GHOSTTY_CLIPBOARD_LOCATION_STANDARD => :standard,
                                 L.GHOSTTY_CLIPBOARD_LOCATION_SELECTION => :selection,
                                 L.GHOSTTY_CLIPBOARD_LOCATION_PRIMARY => :primary)

# Passes the plain-text representation on, or "" to clear; other representations are refused.
function c_clipboard_write(::L.GhosttyTerminal, ud::Ptr{Cvoid}, wptr::Ptr{L.GhosttyClipboardWrite})
    w = unsafe_load(wptr)
    contents = [unsafe_load(w.contents, i) for i in 1:w.contents_len]
    i = findfirst(c -> startswith(cstring(c.mime.ptr, c.mime.len), "text/plain"), contents)
    result = L.GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED
    if isempty(contents) || !isnothing(i)
        text = isempty(contents) ? "" : cstring(contents[i].data.ptr, contents[i].data.len)
        run_callback(terminal_from(ud), :clipboard_write, text, CLIPBOARD_LOCATIONS[w.location])
        result = L.GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS
    end
    reply = Ref(L.GhosttyClipboardWriteReply(sizeof(L.GhosttyClipboardWriteReply), result, false))
    @ccall $(w.reply)(wptr::Ptr{L.GhosttyClipboardWrite}, reply::Ref{L.GhosttyClipboardWriteReply})::Cvoid
    return nothing
end

const SEMANTIC_KINDS = Dict(L.GHOSTTY_SEMANTIC_PROMPT_PROMPT_START => :prompt_start,
                            L.GHOSTTY_SEMANTIC_PROMPT_INPUT_START => :input_start,
                            L.GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START => :output_start,
                            L.GHOSTTY_SEMANTIC_PROMPT_COMMAND_END => :command_end)

function c_semantic_prompt(::L.GhosttyTerminal, ud::Ptr{Cvoid}, ev::Ptr{L.GhosttyTerminalSemanticPrompt})
    e = unsafe_load(ev)
    event = (kind = get(SEMANTIC_KINDS, e.kind, :unknown),
             exit_code = e.has_exit_code ? Int(e.exit_code) : nothing,
             command = cstring(e.command.ptr, e.command.len))
    run_callback(terminal_from(ud), :semantic_prompt, event)
    return nothing
end

function set_callback!(t::Terminal, name::Symbol, opt, f, cfunc::Ptr{Cvoid})
    if f === nothing
        delete!(t.callbacks, name)
        setopt!(t, opt, C_NULL)
    else
        t.callbacks[name] = f
        setopt!(t, opt, cfunc)
    end
    return t
end

"""
    on_write_pty!(f, t::Terminal)

Call `f(reply::String)` when the terminal answers the program, e.g. a cursor
position report for `ESC [ 6 n` or device attributes. Forward `reply` to the
program's input to emulate a real terminal. `f = nothing` removes it.
"""
on_write_pty!(f, t::Terminal) = set_callback!(t, :write_pty, L.GHOSTTY_TERMINAL_OPT_WRITE_PTY, f,
    @cfunction(c_write_pty, Cvoid, (L.GhosttyTerminal, Ptr{Cvoid}, Ptr{UInt8}, Csize_t)))

"""
    on_bell!(f, t::Terminal)

Call `f()` on BEL.
"""
on_bell!(f, t::Terminal) = set_callback!(t, :bell, L.GHOSTTY_TERMINAL_OPT_BELL, f,
    @cfunction(c_bell, Cvoid, (L.GhosttyTerminal, Ptr{Cvoid})))

"""
    on_render_hold!(f, t::Terminal)

Call `f(held::Bool)` when the program asks the terminal to stop updating the
screen (`held = true`) and when it allows updates again. Today this is driven
by synchronized output (mode 2026): a renderer should keep showing the last
frame during a hold, so that a screen the program redraws in pieces never
appears half-drawn. Holds also end on a full reset or a resize. As a program
may never end a hold, renderers usually give up waiting after a timeout.
"""
on_render_hold!(f, t::Terminal) = set_callback!(t, :render_hold, L.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, f,
    @cfunction(c_render_hold, Cvoid, (L.GhosttyTerminal, Ptr{Cvoid}, Bool)))

"""
    on_title_changed!(f, t::Terminal)

Call `f(title::String)` when the program sets the window title.
"""
on_title_changed!(f, t::Terminal) = set_callback!(t, :title_changed, L.GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, f,
    @cfunction(c_title_changed, Cvoid, (L.GhosttyTerminal, Ptr{Cvoid})))

"""
    on_clipboard_write!(f, t::Terminal)

Call `f(text::String, location::Symbol)` when the program writes to the
clipboard (OSC 52, OSC 1337 Copy or the kitty clipboard protocol), with
`location` one of `:standard`, `:selection` and `:primary`. `text` is `""`
when the program clears the clipboard. Only plain text is accepted. Reads are
not supported. `f = nothing` removes it.
"""
on_clipboard_write!(f, t::Terminal) = set_callback!(t, :clipboard_write, L.GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, f,
    @cfunction(c_clipboard_write, Cvoid, (L.GhosttyTerminal, Ptr{Cvoid}, Ptr{L.GhosttyClipboardWrite})))

"""
    on_semantic_prompt!(f, t::Terminal)

Call `f(event)` for OSC 133 shell-integration marks, where `event` is a named
tuple `(; kind, exit_code, command)` and `kind` is one of `:prompt_start`,
`:input_start`, `:output_start` and `:command_end`.
"""
on_semantic_prompt!(f, t::Terminal) = set_callback!(t, :semantic_prompt, L.GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, f,
    @cfunction(c_semantic_prompt, Cvoid, (L.GhosttyTerminal, Ptr{Cvoid}, Ptr{L.GhosttyTerminalSemanticPrompt})))

################
# Key encoding #
################

const KEY_ALIASES = Dict(:up => :arrow_up, :down => :arrow_down, :left => :arrow_left, :right => :arrow_right,
                         :esc => :escape, :return => :enter, :pageup => :page_up, :pagedown => :page_down)

function ghostty_key(key::Symbol)
    key = get(KEY_ALIASES, key, key)
    name = Symbol("GHOSTTY_KEY_", uppercase(string(key)))
    isdefined(L, name) || throw(ArgumentError("unknown key $key"))
    return getfield(L, name)::L.GhosttyKey
end

# Punctuation keys by the character they type unshifted on a US layout.
const PUNCTUATION_KEYS = Dict(
    '`' => L.GHOSTTY_KEY_BACKQUOTE, '\\' => L.GHOSTTY_KEY_BACKSLASH, '[' => L.GHOSTTY_KEY_BRACKET_LEFT,
    ']' => L.GHOSTTY_KEY_BRACKET_RIGHT, ',' => L.GHOSTTY_KEY_COMMA, '=' => L.GHOSTTY_KEY_EQUAL,
    '-' => L.GHOSTTY_KEY_MINUS, '.' => L.GHOSTTY_KEY_PERIOD, '\'' => L.GHOSTTY_KEY_QUOTE,
    ';' => L.GHOSTTY_KEY_SEMICOLON, '/' => L.GHOSTTY_KEY_SLASH)

function ghostty_key(c::Char)
    if 'a' <= lowercase(c) <= 'z'
        return ghostty_key(Symbol(lowercase(c)))
    elseif '0' <= c <= '9'
        return ghostty_key(Symbol("digit_", c))
    elseif c == ' '
        return L.GHOSTTY_KEY_SPACE
    else
        return get(PUNCTUATION_KEYS, c, L.GHOSTTY_KEY_UNIDENTIFIED)
    end
end

const MODS = (shift = L.GHOSTTY_MODS_SHIFT, ctrl = L.GHOSTTY_MODS_CTRL, alt = L.GHOSTTY_MODS_ALT,
              super = L.GHOSTTY_MODS_SUPER)

"""
    encode(t::Terminal, key; mods = (), action = :press) -> String

The bytes a terminal in the state of `t` sends to the program for a key event,
following its modes (application cursor keys, kitty keyboard flags, ...).
`key` is a `Char` (`'a'`, `'Q'`, `'5'`, ...) or a `Symbol` naming a physical key
(`:enter`, `:up`, `:tab`, `:backspace`, `:f5`, ...); `mods` holds any of
`:shift`, `:ctrl`, `:alt` and `:super`; `action` is `:press`, `:repeat` or
`:release`. `consumed` holds the modifiers the keyboard layout already used to
produce the character, e.g. `(:shift,)` for an `'A'` typed with shift.

```julia
encode(t, :up)               # "\\e[A", or "\\eOA" in application cursor mode
encode(t, 'c'; mods = (:ctrl,)) # "\\x03"
```
"""
function ghostty_mods(mods)
    m = L.GhosttyMods(0)
    for mod in mods
        m |= L.GhosttyMods(get(() -> throw(ArgumentError("unknown modifier $mod")), MODS, mod))
    end
    return m
end

function encode(t::Terminal, key::Union{Char, Symbol}; mods = (), consumed = (), action::Symbol = :press)
    if t.key_encoder == C_NULL
        enc, ev = Ref{L.GhosttyKeyEncoder}(C_NULL), Ref{L.GhosttyKeyEvent}(C_NULL)
        check(L.ghostty_key_encoder_new(C_NULL, enc), :ghostty_key_encoder_new)
        t.key_encoder = enc[]
        check(L.ghostty_key_event_new(C_NULL, ev), :ghostty_key_event_new)
        t.key_event = ev[]
    end
    enc, ev = t.key_encoder, t.key_event
    check(L.ghostty_key_encoder_set_from_terminal(enc, handle(t)), :ghostty_key_encoder_set_from_terminal)
    # `:alt` means Alt on every platform, not a macOS Option key that produces text.
    check(L.ghostty_key_encoder_set(enc, L.GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, Ref(L.GHOSTTY_OPTION_AS_ALT_TRUE)),
          :ghostty_key_encoder_set)
    m = ghostty_mods(mods)
    act = action === :press ? L.GHOSTTY_KEY_ACTION_PRESS : action === :repeat ? L.GHOSTTY_KEY_ACTION_REPEAT :
          action === :release ? L.GHOSTTY_KEY_ACTION_RELEASE : throw(ArgumentError("unknown action $action"))
    text = key isa Char && !iscntrl(key) && :ctrl ∉ mods ? string(key) : ""
    check(L.ghostty_key_event_set_action(ev, act), :ghostty_key_event_set_action)
    check(L.ghostty_key_event_set_key(ev, ghostty_key(key)), :ghostty_key_event_set_key)
    check(L.ghostty_key_event_set_mods(ev, m), :ghostty_key_event_set_mods)
    check(L.ghostty_key_event_set_consumed_mods(ev, ghostty_mods(consumed)), :ghostty_key_event_set_consumed_mods)
    check(L.ghostty_key_event_set_unshifted_codepoint(ev, key isa Char ? UInt32(lowercase(key)) : UInt32(0)),
          :ghostty_key_event_set_unshifted_codepoint)
    buf = Vector{UInt8}(undef, 64)
    n = Ref{Csize_t}(0)
    GC.@preserve text begin
        check(L.ghostty_key_event_set_utf8(ev, L.GhosttyString(pointer(text), ncodeunits(text))),
              :ghostty_key_event_set_utf8)
        r = L.ghostty_key_encoder_encode(enc, ev, buf, length(buf), n)
        if r == L.GHOSTTY_OUT_OF_SPACE
            resize!(buf, n[])
            r = L.ghostty_key_encoder_encode(enc, ev, buf, length(buf), n)
        end
        check(r, :ghostty_key_encoder_encode)
    end
    return String(resize!(buf, n[]))
end

"""
    encode_focus(t::Terminal, focused::Bool) -> String

The bytes to send the program when the terminal gains or loses focus, or `""`
if the program hasn't enabled focus reporting (mode 1004).
"""
function encode_focus(t::Terminal, focused::Bool)
    if !mode(t, :focus_event)
        return ""
    end
    buf = Vector{UInt8}(undef, 8)
    n = Ref{Csize_t}(0)
    check(L.ghostty_focus_encode(focused ? L.GHOSTTY_FOCUS_GAINED : L.GHOSTTY_FOCUS_LOST, buf, length(buf), n),
          :ghostty_focus_encode)
    return String(resize!(buf, n[]))
end

"""
    encode_paste(t::Terminal, text::AbstractString) -> String

The bytes to send the program for pasted `text`: framed as a bracketed paste
if the program enabled it (mode 2004), and with characters that could break
out of the paste replaced. Unbracketed text containing a newline runs
commands as soon as it is pasted; check `GhosttyVT.paste_is_safe` first to
ask the user.
"""
function encode_paste(t::Terminal, text::AbstractString)
    data = Vector{UInt8}(text)
    bracketed = mode(t, :bracketed_paste)
    n = Ref{Csize_t}(0)
    buf = Vector{UInt8}(undef, length(data) + 16)
    r = GC.@preserve data L.ghostty_paste_encode(pointer(data), length(data), bracketed, buf, length(buf), n)
    if r == L.GHOSTTY_OUT_OF_SPACE
        resize!(buf, n[])
        r = GC.@preserve data L.ghostty_paste_encode(pointer(data), length(data), bracketed, buf, length(buf), n)
    end
    check(r, :ghostty_paste_encode)
    return String(resize!(buf, n[]))
end

"""
    paste_is_safe(text::AbstractString) -> Bool

Whether pasting `text` can't run commands, whatever the terminal's state:
false if it contains a line break or the end of a bracketed paste.
"""
paste_is_safe(text::AbstractString) = L.ghostty_paste_is_safe(text, ncodeunits(text))

#########
# Mouse #
#########

"""
    mouse_tracking(t::Terminal) -> Bool

Whether the program asked for mouse events (any of the X10, normal, button or
any-event tracking modes). If not, mouse input is the terminal's own, e.g.
for selecting text.
"""
mouse_tracking(t::Terminal) = getdata(t, L.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, Bool)

const MOUSE_BUTTONS = (left = L.GHOSTTY_MOUSE_BUTTON_LEFT, right = L.GHOSTTY_MOUSE_BUTTON_RIGHT,
                       middle = L.GHOSTTY_MOUSE_BUTTON_MIDDLE, wheel_up = L.GHOSTTY_MOUSE_BUTTON_FOUR,
                       wheel_down = L.GHOSTTY_MOUSE_BUTTON_FIVE, wheel_left = L.GHOSTTY_MOUSE_BUTTON_SIX,
                       wheel_right = L.GHOSTTY_MOUSE_BUTTON_SEVEN)

"""
    encode_mouse(t::Terminal, action, button, x, y; cell_size, screen_size, mods = (), any_pressed = false) -> String

The bytes a terminal in the state of `t` sends the program for a mouse event,
following its tracking mode and format, or `""` if the program doesn't want
this event. `action` is `:press`, `:release` or `:motion`; `button` is one of
`:left`, `:right`, `:middle`, `:wheel_up`, `:wheel_down`, `:wheel_left` and
`:wheel_right`, or `nothing` for motion without a button. A wheel step is a
`:press` of a wheel button.

`(x, y)` is the pointer position in pixels from the top-left corner of the
grid, `cell_size` and `screen_size` are `(width, height)` in pixels.
`any_pressed` says whether any button is held, which decides whether motion is
reported in button-event tracking mode. Motion within the same cell is not
reported again.
"""
function encode_mouse(t::Terminal, action::Symbol, button::Union{Symbol, Nothing}, x::Real, y::Real;
                      cell_size, screen_size, mods = (), any_pressed::Bool = false)
    if t.mouse_encoder == C_NULL
        enc, ev = Ref{L.GhosttyMouseEncoder}(C_NULL), Ref{L.GhosttyMouseEvent}(C_NULL)
        check(L.ghostty_mouse_encoder_new(C_NULL, enc), :ghostty_mouse_encoder_new)
        t.mouse_encoder = enc[]
        check(L.ghostty_mouse_event_new(C_NULL, ev), :ghostty_mouse_event_new)
        t.mouse_event = ev[]
        check(L.ghostty_mouse_encoder_set(t.mouse_encoder, L.GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, Ref(true)),
              :ghostty_mouse_encoder_set)
    end
    enc, ev = t.mouse_encoder, t.mouse_event
    check(L.ghostty_mouse_encoder_set_from_terminal(enc, handle(t)), :ghostty_mouse_encoder_set_from_terminal)
    sz = Ref(L.GhosttyMouseEncoderSize(sizeof(L.GhosttyMouseEncoderSize), round(UInt32, screen_size[1]),
                                       round(UInt32, screen_size[2]), round(UInt32, cell_size[1]),
                                       round(UInt32, cell_size[2]), 0, 0, 0, 0))
    check(L.ghostty_mouse_encoder_set(enc, L.GHOSTTY_MOUSE_ENCODER_OPT_SIZE, sz), :ghostty_mouse_encoder_set)
    check(L.ghostty_mouse_encoder_set(enc, L.GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, Ref(any_pressed)),
          :ghostty_mouse_encoder_set)

    act = action === :press ? L.GHOSTTY_MOUSE_ACTION_PRESS : action === :release ? L.GHOSTTY_MOUSE_ACTION_RELEASE :
          action === :motion ? L.GHOSTTY_MOUSE_ACTION_MOTION : throw(ArgumentError("unknown action $action"))
    check(L.ghostty_mouse_event_set_action(ev, act), :ghostty_mouse_event_set_action)
    if isnothing(button)
        check(L.ghostty_mouse_event_clear_button(ev), :ghostty_mouse_event_clear_button)
    else
        b = get(() -> throw(ArgumentError("unknown button $button")), MOUSE_BUTTONS, button)
        check(L.ghostty_mouse_event_set_button(ev, b), :ghostty_mouse_event_set_button)
    end
    check(L.ghostty_mouse_event_set_mods(ev, ghostty_mods(mods)), :ghostty_mouse_event_set_mods)
    check(L.ghostty_mouse_event_set_position(ev, L.GhosttyMousePosition(x, y)), :ghostty_mouse_event_set_position)

    buf = Vector{UInt8}(undef, 64)
    n = Ref{Csize_t}(0)
    check(L.ghostty_mouse_encoder_encode(enc, ev, buf, length(buf), n), :ghostty_mouse_encoder_encode)
    return String(resize!(buf, n[]))
end

#############
# Selection #
#############

const GESTURE_EVENTS = (press = L.GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS,
                        release = L.GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE,
                        drag = L.GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG)

"""
    select!(t::Terminal, event, row, col; x, y, cell_width, screen_height, time = time_ns(), rectangle = false)

Feed a mouse event to the terminal's selection gesture, which turns presses,
drags and releases into a selection the way Ghostty does: a drag selects
cells, a double click words and a triple click lines. `event` is `:press`,
`:drag` or `:release`; `(row, col)` is the 1-based cell under the pointer in
the viewport (what is on screen, including scrollback), and `(x, y)` its
position in pixels from the top-left corner of the grid. `cell_width` and the
grid's `screen_height` (in pixels) decide which half of a cell a drag ends in
and whether it left the grid. Presses less than `repeat_interval` apart (both
in nanoseconds, like `time`) and within a cell's width of each other count as
a double or triple click.

The selection is installed in the terminal, so the render state reports it per
row, and [`selected_text`](@ref) returns its text. A press that starts a new
selection clears the old one.
"""
function select!(t::Terminal, event::Symbol, row::Integer, col::Integer; x::Real, y::Real, cell_width::Real,
                 screen_height::Real, time::Integer = Base.time_ns(), repeat_interval::Integer = 500_000_000,
                 rectangle::Bool = false)
    if t.gesture == C_NULL
        g = Ref{L.GhosttySelectionGesture}(C_NULL)
        check(L.ghostty_selection_gesture_new(C_NULL, g), :ghostty_selection_gesture_new)
        t.gesture = g[]
    end
    type = get(() -> throw(ArgumentError("unknown selection event $event")), GESTURE_EVENTS, event)
    ev = Ref{L.GhosttySelectionGestureEvent}(C_NULL)
    check(L.ghostty_selection_gesture_event_new(C_NULL, ev, type), :ghostty_selection_gesture_event_new)
    try
        ref = gridref(t, L.GHOSTTY_POINT_TAG_VIEWPORT, row, col)
        set(opt, value) = check(L.ghostty_selection_gesture_event_set(ev[], opt, value),
                                :ghostty_selection_gesture_event_set)
        set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, ref)
        if event != :release
            set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, Ref(L.GhosttySurfacePosition(x, y)))
        end
        if event == :press
            set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_TIME_NS, Ref{UInt64}(time))
            set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_INTERVAL_NS, Ref{UInt64}(repeat_interval))
            set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_DISTANCE, Ref{Cdouble}(cell_width))
        elseif event == :drag
            geometry = L.GhosttySelectionGestureGeometry(size(t)[2], max(1, round(UInt32, cell_width)), 0,
                                                         max(1, round(UInt32, screen_height)))
            set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, Ref(geometry))
            set(L.GHOSTTY_SELECTION_GESTURE_EVENT_OPT_RECTANGLE, Ref(rectangle))
        end
        sel = Ref{L.GhosttySelection}()
        r = L.ghostty_selection_gesture_event(t.gesture, handle(t), ev[], sel)
        if r == L.GHOSTTY_SUCCESS
            setopt!(t, L.GHOSTTY_TERMINAL_OPT_SELECTION, sel)
        elseif r == L.GHOSTTY_NO_VALUE
            if event == :press
                clear_selection!(t)
            end
        else
            check(r, :ghostty_selection_gesture_event)
        end
    finally
        L.ghostty_selection_gesture_event_free(ev[])
    end
    return t
end

"""
    clear_selection!(t::Terminal)
"""
clear_selection!(t::Terminal) = (setopt!(t, L.GHOSTTY_TERMINAL_OPT_SELECTION, C_NULL); t)

"""
    selected_text(t::Terminal) -> String

The selected text as Ghostty copies it to the clipboard (unwrapped, trailing
spaces trimmed), or `""` if nothing is selected.
"""
selected_text(t::Terminal) = format(t; selection = true, unwrap = true, trim = true)

end # module

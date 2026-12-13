using GhosttyVT
using GhosttyVT: LibGhosttyVT
using Test

@testset "write and read back" begin
    t = Terminal(20, 5)
    @test size(t) == (5, 20)
    print(t, "Hello, \e[1;32mworld\e[0m!\r\n")
    @test format(t) == "Hello, world!"
    @test cursor(t) == (2, 1)
    @test t[1, 1].text == "H"
    @test t[1, 1].style == Style()
    w = t[1, 8]
    @test w.text == "w" && w.style.bold && w.style.fg == 0x02
    @test t[1, 20].text == ""
    @test sprint(show, t) == "Terminal(20×5, cursor at (2, 1))"
end

@testset "cells" begin
    t = Terminal(10, 3)
    write(t, "界é\e[38;2;1;2;3mX\e[0m\e[4:3mU\e[0m")
    row = cells(t, 1)
    @test length(row) == 10
    @test row[1].text == "界" && row[1].width == 2
    @test row[2].width == 0
    @test row[3].text == "é"
    @test row[4].style.fg == RGB(1, 2, 3)
    @test row[5].style.underline == :curly
    write(t, "\e]8;;https://julialang.org\e\\link\e]8;;\e\\")
    @test t[1, 6].hyperlink == "https://julialang.org"
    @test t[1, 10].hyperlink == ""
end

@testset "scrollback" begin
    t = Terminal(10, 3)
    for i in 1:10
        print(t, i, "\r\n")
    end
    @test nrows(t) == 3
    @test nrows(t; scrollback = true) == 11
    @test cells(t, 1; scrollback = true)[1].text == "1"
    @test cells(t, 1)[1].text == "9"
    @test format(t) == join(1:10, '\n')
    s = Terminal(10, 3; scrollback_bytes = 0)
    for i in 1:10
        print(s, i, "\r\n")
    end
    @test nrows(s; scrollback = true) == 3
    # Pruned a page at a time, so somewhat more than the limit is kept.
    s = Terminal(80, 3; scrollback_lines = 100)
    for i in 1:5000
        print(s, i, "\r\n")
    end
    @test 100 <= nrows(s; scrollback = true) < 5000
    @test cells(s, 1)[1].text == "4"                # "4999"
end

@testset "colors" begin
    L = LibGhosttyVT
    palette(t) = GhosttyVT.getdata(t, L.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, NTuple{256, L.GhosttyColorRgb})
    default = palette(Terminal())
    t = Terminal(; palette = [RGB(1, 2, 3), RGB(4, 5, 6)], foreground = RGB(7, 8, 9), background = RGB(10, 11, 12))
    @test palette(t)[1] == L.GhosttyColorRgb(1, 2, 3)
    @test palette(t)[2] == L.GhosttyColorRgb(4, 5, 6)
    @test palette(t)[3:end] == default[3:end]
    @test GhosttyVT.getdata(t, L.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, L.GhosttyColorRgb) == L.GhosttyColorRgb(7, 8, 9)
    @test GhosttyVT.getdata(t, L.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND, L.GhosttyColorRgb) == L.GhosttyColorRgb(10, 11, 12)
    set_colors!(t; cursor = RGB(13, 14, 15))
    @test GhosttyVT.getdata(t, L.GHOSTTY_TERMINAL_DATA_COLOR_CURSOR, L.GhosttyColorRgb) == L.GhosttyColorRgb(13, 14, 15)
    @test palette(t)[1] == L.GhosttyColorRgb(1, 2, 3)
    @test_throws ArgumentError set_colors!(t; palette = fill(RGB(0, 0, 0), 257))
end

@testset "sequences" begin
    t = Terminal(20, 5)
    write(t, "abcdef\e[4D\e[2P")           # DCH
    @test format(t) == "abef"
    write(t, "\e[2J\e[Hmain\e[?1049hALT")    # alternate screen
    @test active_screen(t) == :alternate
    @test format(t) == "    ALT"               # the cursor keeps its column
    write(t, "\e[?1049l")
    @test active_screen(t) == :primary
    @test format(t) == "main"
    write(t, "\e]0;my title\a\e]7;file://host/tmp/dir\a")
    @test title(t) == "my title"
    @test pwd(t) == "file://host/tmp/dir"
end

@testset "modes" begin
    t = Terminal()
    @test !mode(t, :bracketed_paste)
    write(t, "\e[?2004h")
    @test mode(t, :bracketed_paste)
    @test mode(t, 2004)
    @test mode(t, :cursor_visible) && cursor_visible(t)
    write(t, "\e[?25l")
    @test !cursor_visible(t)
    @test !mode(t, 4; ansi = true)
    write(t, "\e[4h")
    @test mode(t, :insert)
    @test_throws ArgumentError mode(t, :no_such_mode)
end

@testset "resize and reset" begin
    t = Terminal(10, 3)
    print(t, "0123456789abc")
    @test format(t) == "0123456789\nabc"
    resize!(t, 20, 3)
    @test format(t) == "0123456789abc"
    reset!(t)
    @test format(t) == ""
end

@testset "formats" begin
    t = Terminal(20, 3)
    write(t, "plain \e[1mbold\e[0m")
    @test format(t, :plain) == "plain bold"
    @test occursin("\e[", format(t, :vt))
    html = format(t, :html)
    @test occursin("bold", html) && occursin("<", html)
    @test repr(MIME"text/html"(), t) == html
    @test occursin("--vt-palette-0:", html)
    bare = format(t, :html; extras = false)
    @test !occursin("<style", bare) && occursin("bold", bare)
    @test_throws ArgumentError format(t, :pdf)
end

@testset "linefeed mode" begin
    t = Terminal(20, 4)
    write(t, "a\nb")
    @test format(t) == "a\n b"
    t = Terminal(20, 4; linefeed = true)
    write(t, "a\nb")
    @test format(t) == "a\nb"
end

@testset "callbacks" begin
    t = Terminal(20, 5)
    replies = String[]
    on_write_pty!(r -> push!(replies, r), t)
    write(t, "ab\e[6n")
    @test replies == ["\e[1;3R"]
    rang = Ref(0)
    on_bell!(() -> rang[] += 1, t)
    write(t, "\a\a")
    @test rang[] == 2
    titles = String[]
    on_title_changed!(s -> push!(titles, s), t)
    write(t, "\e]2;one\a\e]2;two\a")
    @test titles == ["one", "two"]
    copies = []
    on_clipboard_write!((s, loc) -> push!(copies, (s, loc)), t)
    write(t, "\e]52;c;aMOpbGxv\a\e]52;p;eA==\e\\")  # base64 of "héllo" and "x"
    @test copies == [("héllo", :standard), ("x", :primary)]
    events = []
    on_semantic_prompt!(e -> push!(events, e), t)
    write(t, "\e]133;A\ajulia> \e]133;B\a1+1\r\n\e]133;C\a2\r\n\e]133;D;0\a")
    @test [e.kind for e in events] == [:prompt_start, :input_start, :output_start, :command_end]
    @test events[end].exit_code == 0
    on_bell!(() -> error("boom"), t)
    @test_throws CapturedException write(t, "\a")
    write(t, "ok")                                  # the error is not sticky
    on_bell!(nothing, t)
    write(t, "\a")
end

@testset "key encoding" begin
    t = Terminal()
    @test encode(t, 'a') == "a"
    @test encode(t, 'A'; mods = (:shift,)) == "A"
    @test encode(t, 'c'; mods = (:ctrl,)) == "\x03"
    @test encode(t, :enter) == "\r"
    @test encode(t, :up) == "\e[A"
    write(t, "\e[?1h")                              # application cursor keys
    @test encode(t, :up) == "\eOA"
    @test encode(t, :up; mods = (:ctrl,)) == "\e[1;5A"
    @test encode(t, 'x'; mods = (:alt,)) == "\ex"
    @test encode(t, '-'; mods = (:alt,)) == "\e-"
    @test encode(t, ' '; mods = (:ctrl,)) == "\0"
    @test_throws ArgumentError encode(t, :nope)
    write(t, "\e[>1u")                              # kitty keyboard: disambiguate
    @test encode(t, :enter; mods = (:shift,)) == "\e[13;2u"
    @test encode(t, 'A'; consumed = (:shift,)) == "A"
end

@testset "focus and paste" begin
    t = Terminal()
    @test encode_focus(t, true) == ""
    write(t, "\e[?1004h")
    @test encode_focus(t, true) == "\e[I"
    @test encode_focus(t, false) == "\e[O"
    @test encode_paste(t, "a\nb") == "a\rb"
    write(t, "\e[?2004h")
    @test encode_paste(t, "a\nb") == "\e[200~a\nb\e[201~"
    @test GhosttyVT.paste_is_safe("ab")
    @test !GhosttyVT.paste_is_safe("a\nb")
end

@testset "render hold" begin
    t = Terminal()
    holds = Bool[]
    on_render_hold!(h -> push!(holds, h), t)
    write(t, "\e[?2026hframe\e[?2026l")
    @test holds == [true, false]
end

@testset "mouse" begin
    t = Terminal(80, 24)
    kw = (cell_size = (10, 20), screen_size = (800, 480))
    @test !mouse_tracking(t)
    @test encode_mouse(t, :press, :left, 25, 45; kw...) == ""
    write(t, "\e[?1000h\e[?1006h")                  # normal tracking, SGR format
    @test mouse_tracking(t)
    @test encode_mouse(t, :press, :left, 25, 45; kw...) == "\e[<0;3;3M"
    @test encode_mouse(t, :release, :left, 25, 45; kw...) == "\e[<0;3;3m"
    @test encode_mouse(t, :press, :wheel_up, 5, 5; kw...) == "\e[<64;1;1M"
    @test encode_mouse(t, :motion, nothing, 55, 5; kw...) == ""   # normal mode reports no motion
end

@testset "selection" begin
    t = Terminal(20, 3)
    write(t, "hello world\r\nsecond line")
    kw = (cell_width = 10, screen_height = 60)
    @test selected_text(t) == ""
    select!(t, :press, 1, 1; x = 1, y = 5, kw...)
    select!(t, :drag, 1, 5; x = 49, y = 5, kw...)
    select!(t, :release, 1, 5; x = 49, y = 5, kw...)
    @test selected_text(t) == "hello"
    # A double click selects a word.
    now = time_ns()
    select!(t, :press, 2, 9; x = 85, y = 25, time = now, kw...)
    select!(t, :release, 2, 9; x = 85, y = 25, kw...)
    select!(t, :press, 2, 9; x = 85, y = 25, time = now + 1000, kw...)
    @test selected_text(t) == "line"
    clear_selection!(t)
    @test selected_text(t) == ""
end

@testset "close" begin
    t = Terminal()
    close(t)
    @test !isopen(t)
    @test_throws ArgumentError write(t, "x")
    close(t)
end

@testset "raw API" begin
    @test LibGhosttyVT.ghostty_mode_value(LibGhosttyVT.GHOSTTY_MODE_BRACKETED_PASTE) == 2004
end

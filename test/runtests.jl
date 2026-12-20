using PhysiCellDashboard
using Test

# Both are dependencies of the package, so the test environment has them.
using HTTP
using JSON3

const PCD = PhysiCellDashboard

# Body of an `HTTP.Response` as a string. Older HTTP.jl keeps the body as bytes, which `String`
# takes over (hence the copy); newer HTTP.jl keeps it as a `String` already.
body_text(resp) = resp.body isa AbstractString ? String(resp.body) : String(copy(resp.body))

# Call the router's handler directly, without starting a server.
hit(handler, method, target) = handler(HTTP.Request(method, target))

# A folder laid out like PhysiCell output. The dashboard only looks at
# file names until it renders, so the files can be empty.
function fake_output_dir(names)
    dir = mktempdir()
    for name in names
        touch(joinpath(dir, name))
    end
    return dir
end

@testset "PhysiCellDashboard.jl" begin

    @testset "check_size" begin
        lo, hi = PCD.SIZE_LIMITS

        @test PCD.check_size(lo, lo) === nothing
        @test PCD.check_size(hi, hi) === nothing
        @test PCD.check_size(700, 500) === nothing

        @test_throws ArgumentError PCD.check_size(lo - 1, 700)
        @test_throws ArgumentError PCD.check_size(700, lo - 1)
        @test_throws ArgumentError PCD.check_size(hi + 1, 700)
        @test_throws ArgumentError PCD.check_size(700, hi + 1)
        @test_throws ArgumentError PCD.check_size(0, 0)
        @test_throws ArgumentError PCD.check_size(-700, 700)
    end

    @testset "check_fps" begin
        lo, hi = PCD.FPS_LIMITS

        @test PCD.check_fps(lo) === nothing
        @test PCD.check_fps(hi) === nothing
        @test PCD.check_fps(2) === nothing
        @test PCD.check_fps(PCD.DEFAULT_FPS) === nothing

        @test_throws ArgumentError PCD.check_fps(0)
        @test_throws ArgumentError PCD.check_fps(-1)
        @test_throws ArgumentError PCD.check_fps(hi + 1)
        @test_throws ArgumentError PCD.check_fps(NaN)
        @test_throws ArgumentError PCD.check_fps(Inf)
    end

    @testset "DashboardState" begin
        dir = mktempdir()

        state = PCD.DashboardState(dir)
        @test state.output_dir == dir
        @test state.current_frame == -1
        @test state.latest_frame == -1
        @test state.playing
        @test state.running
        @test state.server === nothing
        @test state.width == PCD.DEFAULT_WIDTH
        @test state.height == PCD.DEFAULT_HEIGHT
        @test state.fps == PCD.DEFAULT_FPS
        @test isdir(state.cache_dir)

        state = PCD.DashboardState(dir; width = 500, height = 400, fps = 4)
        @test (state.width, state.height, state.fps) == (500, 400, 4.0)

        # The constructor is where every entry point gets validated.
        @test_throws ArgumentError PCD.DashboardState(dir; width = 50)
        @test_throws ArgumentError PCD.DashboardState(dir; height = 5000)
        @test_throws ArgumentError PCD.DashboardState(dir; fps = 0)

        # Shutting down with no server attached just stops the loop,
        # and is safe to repeat.
        PCD.request_shutdown!(state)
        @test !state.running
        PCD.request_shutdown!(state)
        @test !state.running
    end

    @testset "frame_path" begin
        path = PCD.frame_path("cache", 3, 700, 500)
        @test path == joinpath("cache", "frame00000003_700x500.png")

        # Different sizes of the same frame get different files.
        @test PCD.frame_path("cache", 3, 700, 700) != path

        state = PCD.DashboardState(mktempdir(); width = 640, height = 480)
        @test PCD.frame_path(state, 12) ==
              joinpath(state.cache_dir, "frame00000012_640x480.png")

        # The state form follows the state's current size.
        state.width = 320
        @test PCD.frame_path(state, 12) ==
              joinpath(state.cache_dir, "frame00000012_320x480.png")
    end

    @testset "latest_snapshot_index" begin
        @test PCD.latest_snapshot_index(mktempdir()) == -1

        dir = fake_output_dir([
            "initial.xml",
            "final.xml",
            "output00000000.xml",
            "output00000002.xml",
            "output00000010.xml",
            "output00000011_cells.mat",  # not a snapshot XML
            "output00000012.xml.tmp",    # not a snapshot XML
            "PhysiCell_settings.xml",
        ])
        @test PCD.latest_snapshot_index(dir) == 10

        dir = fake_output_dir(["initial.xml", "final.xml"])
        @test PCD.latest_snapshot_index(dir) == -1
    end

    @testset "read_save_folder" begin
        dir = mktempdir()

        config = joinpath(dir, "PhysiCell_settings.xml")
        write(config, """
            <PhysiCell_settings version="devel-version">
                <save>
                    <folder>  my_output  </folder>
                    <full_data><enable>true</enable></full_data>
                </save>
            </PhysiCell_settings>
            """)
        @test PCD.read_save_folder(config) == "my_output"

        no_save = joinpath(dir, "no_save.xml")
        write(no_save, "<PhysiCell_settings><overall/></PhysiCell_settings>")
        @test PCD.read_save_folder(no_save) === nothing

        no_folder = joinpath(dir, "no_folder.xml")
        write(no_folder, "<PhysiCell_settings><save/></PhysiCell_settings>")
        @test PCD.read_save_folder(no_folder) === nothing

        missing_file = joinpath(dir, "does_not_exist.xml")
        result = @test_logs (:warn, r"Could not parse config XML") match_mode=:any PCD.read_save_folder(missing_file)
        @test result === nothing
    end

    @testset "resolve_output_dir" begin
        dir = mktempdir()

        # An explicit -o wins.
        out = joinpath(dir, "out")
        @test PCD.resolve_output_dir(`./project -o $out`) == out

        # Otherwise the config named as the second argument is read.
        from_config = joinpath(dir, "from_config")
        config = joinpath(dir, "settings.xml")
        write(config, "<PhysiCell_settings><save><folder>$(from_config)</folder></save></PhysiCell_settings>")
        @test PCD.resolve_output_dir(`./project $config`) == from_config

        # Neither: warn and fall back to ./output.
        missing_config = joinpath(dir, "missing.xml")
        result = @test_logs (:warn, r"Could not determine the output directory") PCD.resolve_output_dir(`./project $missing_config`)
        @test result == abspath("output")
    end

    @testset "parse_size" begin
        @test PCD.parse_size("700x700") == (700, 700)
        @test PCD.parse_size("640x480") == (640, 480)
        @test PCD.parse_size("640×480") == (640, 480)
        @test PCD.parse_size(" 640x480 ") == (640, 480)

        @test_throws ErrorException PCD.parse_size("640")
        @test_throws ErrorException PCD.parse_size("640x")
        @test_throws ErrorException PCD.parse_size("640 x 480")
        @test_throws ErrorException PCD.parse_size("-640x480")
    end

    @testset "router" begin
        state = PCD.DashboardState(mktempdir(); width = 600, height = 500, fps = 3)
        handler = PCD.router(state)

        @testset "GET /" begin
            resp = hit(handler, "GET", "/")
            @test resp.status == 200
            @test HTTP.header(resp, "Content-Type") == "text/html"
            @test occursin("<html>", body_text(resp))
        end

        @testset "GET /state" begin
            resp = hit(handler, "GET", "/state")
            @test resp.status == 200
            @test HTTP.header(resp, "Content-Type") == "application/json"

            s = JSON3.read(body_text(resp))
            @test s.current_frame == -1
            @test s.latest_frame == -1
            @test s.playing == true
            @test s.width == 600
            @test s.height == 500
            @test s.fps == 3.0
        end

        @testset "GET /current.png before any frame is rendered" begin
            @test hit(handler, "GET", "/current.png").status == 404
        end

        @testset "play / pause / toggle" begin
            @test hit(handler, "POST", "/pause").status == 200
            @test !state.playing
            @test hit(handler, "POST", "/play").status == 200
            @test state.playing
            @test hit(handler, "POST", "/toggle").status == 200
            @test !state.playing
            @test hit(handler, "POST", "/toggle").status == 200
            @test state.playing
        end

        @testset "POST /size" begin
            # current_frame is still -1, so a valid size doesn't re-render.
            @test hit(handler, "POST", "/size?width=800&height=300").status == 200
            @test (state.width, state.height) == (800, 300)

            s = JSON3.read(body_text(hit(handler, "GET", "/state")))
            @test (s.width, s.height) == (800, 300)

            for target in (
                "/size",
                "/size?width=800",
                "/size?height=300",
                "/size?width=abc&height=300",
                "/size?width=8.5&height=300",
                "/size?width=50&height=300",     # below SIZE_LIMITS
                "/size?width=800&height=99999",  # above SIZE_LIMITS
            )
                @test hit(handler, "POST", target).status == 400
            end

            # Rejected requests leave the size alone.
            @test (state.width, state.height) == (800, 300)
        end

        @testset "POST /fps" begin
            @test hit(handler, "POST", "/fps?value=5").status == 200
            @test state.fps == 5.0
            @test hit(handler, "POST", "/fps?value=0.5").status == 200
            @test state.fps == 0.5

            for target in (
                "/fps",
                "/fps?value=fast",
                "/fps?value=0",
                "/fps?value=-2",
                "/fps?value=1000",
                "/fps?value=NaN",
            )
                @test hit(handler, "POST", target).status == 400
            end

            @test state.fps == 0.5
        end

        @testset "unknown routes and wrong methods" begin
            @test hit(handler, "GET", "/nope").status == 404
            @test hit(handler, "POST", "/nope").status == 404

            # Commands only answer POST.
            @test hit(handler, "GET", "/play").status == 404
            @test hit(handler, "GET", "/size?width=900&height=300").status == 404
            @test (state.width, state.height) == (800, 300)
        end
    end
end

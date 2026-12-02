using Garden
using Test
using Aqua
using JET

@testset "Garden.jl" begin
    @testset "Code quality (Aqua.jl)" begin
        Aqua.test_all(Garden)
    end
    @testset "Code linting (JET.jl)" begin
        JET.test_package(Garden; target_modules = (Garden,))
    end
    for (root, dirs, files) in walkdir(@__DIR__)
        for file in filter(contains(r"test_"), files)
            file == "test_phalcon_benchmarks.jl" && continue
            include(file)
        end
    end
    # HerbBenchmarks is not a registered package, so its tests only run when it is available.
    if Base.find_package("HerbBenchmarks") !== nothing
        include("test_phalcon_benchmarks.jl")
    else
        @info "HerbBenchmarks not found, skipping test_phalcon_benchmarks.jl"
    end
end

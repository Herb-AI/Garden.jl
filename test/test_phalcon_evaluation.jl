using Test

import Random

import Garden.Phalcon: _exceeds_output_limit, _output_size_bound, output_interpreter,
    with_outputs!
import Herb: @csgrammar, RuleNode, get_children

rule_index(grammar, rhs) = findfirst(r -> r == rhs, grammar.rules)
concat(a, b) = a * b

@testset "PHALCON evaluation" begin
    @testset "Hand-computed outputs" begin
        grammar = @csgrammar begin
            Int = 0 | 1 | _arg_1
            Int = Int + Int
            Int = Int * Int
        end

        arg = RuleNode(rule_index(grammar, :_arg_1))
        zero = RuleNode(rule_index(grammar, 0))
        one = RuleNode(rule_index(grammar, 1))
        plus = rule_index(grammar, :(Int + Int))
        times = rule_index(grammar, :(Int * Int))

        inputs = [Dict{Symbol, Any}(:_arg_1 => k) for k in 1:3]
        interp = output_interpreter(grammar; target_module = @__MODULE__)

        programs_and_outputs = [
            (arg, Any[1, 2, 3]),
            (zero, Any[0, 0, 0]),
            (one, Any[1, 1, 1]),
            (RuleNode(plus, [one, arg]), Any[2, 3, 4]),
            (
                RuleNode(times, [RuleNode(plus, [one, arg]), RuleNode(plus, [arg, zero])]),
                Any[2, 6, 12],
            ),
            (
                RuleNode(plus, [RuleNode(times, [arg, arg]), RuleNode(times, [one, one])]),
                Any[2, 5, 10],
            ),
        ]

        for (program, expected) in programs_and_outputs
            @test with_outputs!(interp, program, inputs) === program
            @test program._val == expected
            @test all(child._val !== nothing for child in get_children(program))
        end
    end

    @testset "An example that throws gets nothing" begin
        grammar = @csgrammar begin
            Int = 1 | _arg_1
            Int = div(Int, Int)
        end

        interp = output_interpreter(grammar; target_module = @__MODULE__)
        div_rule = rule_index(grammar, :(div(Int, Int)))
        arg = RuleNode(rule_index(grammar, :_arg_1))
        inputs = [Dict{Symbol, Any}(:_arg_1 => k) for k in [1, 0, 2]]

        program = RuleNode(div_rule, [arg, arg])
        @test with_outputs!(interp, program, inputs)._val == Any[1, nothing, 1]
        @test arg._val == Any[1, 0, 2]

        # A failed child output makes the parent fail on that example only.
        nested = RuleNode(div_rule, [arg, RuleNode(div_rule, [arg, arg])])
        @test with_outputs!(interp, nested, inputs)._val == Any[1, nothing, 2]

        # Without any exception the batch result is returned unchanged.
        safe = RuleNode(div_rule, [arg, RuleNode(rule_index(grammar, 1))])
        @test with_outputs!(interp, safe, inputs)._val == [1, 0, 2]
    end

    @testset "Output limit turns every example into nothing" begin
        grammar = @csgrammar begin
            ntString = "a" | _arg_1
            ntString = concat(ntString, ntString)
        end

        interp = output_interpreter(grammar; target_module = @__MODULE__)
        arg = RuleNode(rule_index(grammar, :_arg_1))
        concat = rule_index(grammar, :(concat(ntString, ntString)))
        program = RuleNode(concat, [arg, arg])
        inputs = [Dict{Symbol, Any}(:_arg_1 => "ab")]

        # "ab" fits, "abab" exceeds the budget by one byte.
        limit = Base.summarysize(Any["abab"]) - 1
        @test Base.summarysize(Any["ab"]) <= limit
        @test Base.summarysize(Any["abab"]) > limit

        @test with_outputs!(
            interp, program, inputs; max_output_bytes = limit
        ) === program
        @test program._val == Any[nothing]
        @test arg._val == Any["ab"]

        # An output of exactly `max_output_bytes` bytes is accepted.
        @test with_outputs!(
            interp, program, inputs; max_output_bytes = limit + 1
        ) === program
        @test program._val == Any["abab"]

        @test with_outputs!(interp, program, inputs) === program
        @test program._val == Any["abab"]
    end

    @testset "Output size bound is an upper bound" begin
        function bound_holds(values)
            bound = _output_size_bound(values)
            bound === nothing && return true
            return bound >= Base.summarysize(values)
        end

        shared = "shared string"
        long = join(fill("needle", 40), " ")
        vectors = AbstractVector[
            Int[],
            Bool[],
            Nothing[],
            String[],
            Any[],
            Any[1, -2, typemax(Int), typemin(Int)],
            Any[true, false, true],
            Any[nothing, nothing, nothing],
            Any[0x01, 0xff],
            Any[1.5, -2.25, 0.0],
            Any['a', 'β'],
            Any[shared, shared, shared],
            Any["", "", ""],
            Any["αβγ", "𝔘𝔫𝔦", "ü"],
            Any[long, long, ""],
            [shared, "other", long],
            String[shared, shared],
            Union{Nothing, Int}[1, nothing, 3, 1],
            Union{Nothing, String}["a", nothing],
        ]

        shrunk_strings = String[shared for _ in 1:100]
        resize!(shrunk_strings, 2)
        push!(vectors, shrunk_strings)
        shrunk_ints = collect(1:100)
        resize!(shrunk_ints, 3)
        push!(vectors, shrunk_ints)

        unassigned = Vector{String}(undef, 4)
        unassigned[2] = "set"
        push!(vectors, unassigned)

        Random.seed!(20240607)
        for _ in 1:200
            n = rand(0:30)
            ints = rand(-10^6:(10^6), n)
            push!(vectors, ints)
            push!(vectors, rand(Bool, n))
            push!(vectors, [rand(Bool) ? nothing : rand(-3:3) for _ in 1:n])
            pieces = [Random.randstring(rand(0:20)) for _ in 1:n]
            if !isempty(pieces)
                pieces[1] = pieces[end]
            end
            push!(vectors, pieces)
        end

        for values in vectors
            @test bound_holds(values)
            exact = Base.summarysize(values)
            for limit in unique([0, 1, 8, 16, 32, 64, 128, exact - 1, exact, exact + 1])
                @test _exceeds_output_limit(values, limit) == (exact > limit)
            end
        end
    end
end

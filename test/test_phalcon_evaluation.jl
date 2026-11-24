using Test

import Random

import HerbBenchmarks
import Garden.Phalcon: output_interpreter, with_outputs!
import Herb: @csgrammar, RuleNode, get_children, make_interpreter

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

    @testset "Evaluation errors propagate" begin
        grammar = @csgrammar begin
            Int = 1 | _arg_1
            Int = div(Int, Int)
        end

        interp = output_interpreter(grammar; target_module = @__MODULE__)
        div_rule = rule_index(grammar, :(div(Int, Int)))
        arg = RuleNode(rule_index(grammar, :_arg_1))
        program = RuleNode(div_rule, [arg, arg])
        inputs = [Dict{Symbol, Any}(:_arg_1 => k) for k in [1, 0, 2]]

        @test_throws DivideError with_outputs!(interp, program, inputs)
        @test arg._val == Any[1, 0, 2]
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

    @testset "Compare with HerbInterpret on PBE_SLIA_Track_2019" begin
        B = HerbBenchmarks.PBE_SLIA_Track_2019
        problem = B.problem_11440431
        grammar = B.grammar_11440431
        inputs = [io.in for io in problem.spec]

        interp = output_interpreter(grammar; target_module = B)
        reference = make_interpreter(grammar; target_module = B)

        Random.seed!(20240607)
        for _ in 1:200
            program = rand(RuleNode, grammar, :Start, 4)

            expected = Vector{Any}(undef, length(inputs))
            failed = false
            for (i, input) in enumerate(inputs)
                try
                    expected[i] = reference(program, input)
                catch
                    failed = true
                    break
                end
            end

            evaluated = true
            try
                with_outputs!(interp, program, inputs)
            catch
                evaluated = false
            end

            @test evaluated == !failed
            if evaluated
                @test program._val == expected
            end
        end
    end
end

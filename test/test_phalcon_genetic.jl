using Test

import Random

import Garden.Phalcon: GeneticIterator, add_to_population!, initialize!, output_interpreter,
    program_cost, with_outputs!
import Herb: @csgrammar, IOExample, Problem, RuleNode, get_children, get_rule

rule_index(grammar, rhs) = findfirst(r -> r == rhs, grammar.rules)

safe_div(a, b) = b == 0 ? nothing : div(a, b)

@testset "PHALCON genetic population" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | _arg_1
        Int = Int + Int
        Int = Int * Int
    end

    inputs = [Dict(:_arg_1 => k) for k in 1:3]
    problem = Problem([IOExample(input, 1000) for input in inputs])

    @testset "Population stays sorted, bounded and output-diverse" begin
        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(1),
            population_size = 5,
            max_extension_cost = 1,
        )
        initialize!(iter)

        @test issorted(iter.population)
        @test length(iter.population) == 5
        @test all(individual.cost == iter.population[1].cost for individual in iter.population)
        @test length(Set(individual.program._val for individual in iter.population)) == 5

        for _ in 1:100
            program = rand(RuleNode, grammar, :Int, 4)
            with_outputs!(iter.interp, program, inputs)
            add_to_population!(iter, program)

            @test issorted(iter.population)
            @test length(iter.population) <= 5
            outputs = [individual.program._val for individual in iter.population]
            @test length(Set(outputs)) == length(outputs)
        end
    end

    @testset "Exact solution has cost -Inf and sorts first" begin
        exact_problem = Problem([IOExample(input, 1) for input in inputs])
        iter = GeneticIterator(
            grammar,
            :Int,
            exact_problem;
            rng = Random.MersenneTwister(2),
            population_size = 10,
        )
        initialize!(iter)

        @test iter.population[1].cost == -Inf
        @test iter.population[1].program._val == [1, 1, 1]
    end

    @testset "Programs that fail are not admitted" begin
        failing_grammar = @csgrammar begin
            Int = 1 | _arg_1
            Int = safe_div(Int, Int)
        end
        failing_inputs = [Dict(:_arg_1 => k) for k in [1, 0, 2]]
        failing_problem = Problem([IOExample(input, 0) for input in failing_inputs])
        failing_interp = output_interpreter(failing_grammar; target_module = @__MODULE__)

        arg = RuleNode(rule_index(failing_grammar, :_arg_1))
        div_rule = rule_index(failing_grammar, :(safe_div(Int, Int)))
        failing = RuleNode(div_rule, [arg, arg])
        with_outputs!(failing_interp, failing, failing_inputs)
        @test any(isnothing, failing._val)

        iter = GeneticIterator(
            failing_grammar,
            :Int,
            failing_problem;
            interp = failing_interp,
        )
        add_to_population!(iter, failing)
        @test isempty(iter.population)
    end

    @testset "Initial extensions per type" begin
        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(3),
            max_extension_cost = 1,
        )
        initialize!(iter)

        zero = RuleNode(rule_index(grammar, 0))
        one = RuleNode(rule_index(grammar, 1))
        arg = RuleNode(rule_index(grammar, :_arg_1))
        plus = rule_index(grammar, :(Int + Int))
        times = rule_index(grammar, :(Int * Int))

        expected = Set(
            [
                zero,
                one,
                arg,
                RuleNode(plus, [one, one]),
                # Only one program per output vector is kept, and the reference
                # order keeps `_arg_1 + 1` here rather than `1 + _arg_1`. Both have
                # the same outputs and the same size.
                RuleNode(plus, [arg, one]),
                RuleNode(plus, [arg, arg]),
                RuleNode(times, [arg, arg]),
            ]
        )

        @test Set(iter.extensions[:Int]) == expected
        @test iter.programs_evaluated > 0
    end
end

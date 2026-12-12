using Test

import Random

import Garden.Phalcon: GeneticIterator, PhalconResult, add_to_population!,
    infer_output_type, initialize!, output_interpreter, phalcon, program_cost,
    program_interpreter, property_grammar, with_outputs!
import Herb: @csgrammar, IOExample, Problem, RuleNode

rule_index(grammar, rhs) = findfirst(r -> r == rhs, grammar.rules)
concat(a, b) = a * b

@testset "PHALCON synthesis loop" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | 2 | _arg_1
        Int = Int + Int
        Int = Int * Int
        Bool = Int == Int
    end

    inputs = [Dict(:_arg_1 => x) for x in 1:5]
    targets = [2x + 1 for x in 1:5]
    problem = Problem(
        [
            IOExample(input, target)
                for (input, target) in zip(inputs, targets)
        ]
    )
    evaluator = output_interpreter(grammar; target_module = @__MODULE__)

    function run_arithmetic()
        return phalcon(
            problem,
            grammar,
            :Int;
            target_module = @__MODULE__,
            property_types = [:Int, :Bool],
            rng = Random.Xoshiro(1234),
            timeout = 60,
        )
    end

    @testset "A primitive that throws on some examples does not stop the search" begin
        div_grammar = @csgrammar begin
            Int = 0 | 1 | 2 | _arg_1
            Int = Int + Int
            Int = div(Int, Int)
            Bool = Int == Int
        end
        div_inputs = [Dict(:_arg_1 => x) for x in 0:4]
        div_problem = Problem([IOExample(input, input[:_arg_1] + 2) for input in div_inputs])
        result = phalcon(
            div_problem,
            div_grammar,
            :Int;
            target_module = @__MODULE__,
            property_types = [:Int, :Bool],
            rng = Random.Xoshiro(1234),
            timeout = 60,
        )
        @test result.solution !== nothing
        div_evaluator = output_interpreter(div_grammar; target_module = @__MODULE__)
        @test with_outputs!(div_evaluator, deepcopy(result.solution), div_inputs)._val ==
            [x + 2 for x in 0:4]
    end

    @testset "Arithmetic task is solved" begin
        result = run_arithmetic()

        @test result isa PhalconResult
        @test result.solution !== nothing
        @test result.solution isa RuleNode
        @test with_outputs!(evaluator, deepcopy(result.solution), inputs)._val == targets
        @test result.programs_evaluated > 0
        @test result.iterations >= 1
        @test result.time >= 0
        @test length(result.properties) + result.failed_property_searches <= 20
    end

    @testset "Prebuilt interpreters give the same result" begin
        property_g, _ = property_grammar(grammar, infer_output_type(grammar, :Int))
        prebuilt = phalcon(
            problem,
            grammar,
            :Int;
            target_module = @__MODULE__,
            property_types = [:Int, :Bool],
            rng = Random.Xoshiro(1234),
            timeout = 60,
            interp = output_interpreter(grammar; target_module = @__MODULE__),
            property_interp = output_interpreter(property_g; target_module = @__MODULE__),
            property_program_interp = program_interpreter(
                property_g;
                target_module = @__MODULE__,
            ),
        )
        built_inside = run_arithmetic()

        @test prebuilt.solution == built_inside.solution
        @test prebuilt.programs_evaluated == built_inside.programs_evaluated
        @test prebuilt.properties_evaluated == built_inside.properties_evaluated
        @test prebuilt.iterations == built_inside.iterations
    end

    @testset "The same seed gives the same result" begin
        first_result = run_arithmetic()
        second_result = run_arithmetic()

        @test first_result.solution == second_result.solution
        @test length(first_result.properties) == length(second_result.properties)
        @test all(
            a.program == b.program &&
                a.target_values == b.target_values &&
                a.agreement == b.agreement &&
                a.evaluations == b.evaluations
                for (a, b) in zip(first_result.properties, second_result.properties)
        )
        @test first_result.failed_property_searches ==
            second_result.failed_property_searches
        @test first_result.programs_evaluated == second_result.programs_evaluated
        @test first_result.properties_evaluated == second_result.properties_evaluated
        @test first_result.iterations == second_result.iterations
    end

    @testset "Timeout returns without a solution" begin
        result = phalcon(
            problem,
            grammar,
            :Int;
            target_module = @__MODULE__,
            property_types = [:Int, :Bool],
            rng = Random.Xoshiro(99),
            timeout = 0.0,
        )

        @test result.solution === nothing
        @test result.iterations == 0
        @test isempty(result.properties)
        @test result.failed_property_searches == 0
    end

    # No program of this grammar outputs negative numbers.
    unsolvable = Problem([IOExample(input, -input[:_arg_1]) for input in inputs])
    function run_unsolvable(; kwargs...)
        return phalcon(
            unsolvable,
            grammar,
            :Int;
            target_module = @__MODULE__,
            property_types = [:Int, :Bool],
            rng = Random.Xoshiro(1),
            timeout = 60,
            kwargs...,
        )
    end

    @testset "Property limits are respected" begin
        no_search = run_unsolvable(max_property_evaluations = 0)
        @test isempty(no_search.properties)
        @test no_search.failed_property_searches == 0
        @test no_search.iterations == 1

        one_property = run_unsolvable(max_properties = 1)
        @test length(one_property.properties) + one_property.failed_property_searches == 1

        # One evaluation is too few to find a property, so every search fails.
        failing = run_unsolvable(max_property_evaluations = 1, max_properties = 3)
        @test isempty(failing.properties)
        @test failing.failed_property_searches == 3
    end

    @testset "A positive timeout stops the search" begin
        result = run_unsolvable(max_properties = 10^6, timeout = 1.0)

        @test result.solution === nothing
        @test result.time < 30
    end

    @testset "A population of terminals still evolves" begin
        # With no properties every cost is 0, so the population holds only
        # terminals and has no member with children to draw parents from.
        small_grammar = @csgrammar begin
            Int = 0 | 1 | 2 | _arg_1
            Int = Int + Int
            Int = Int * Int
        end
        cubic = Problem(
            [
                IOExample(input, input[:_arg_1]^3 + 7) for input in inputs
            ]
        )
        result = phalcon(
            cubic,
            small_grammar,
            :Int;
            target_module = @__MODULE__,
            property_types = [:Int],
            rng = Random.Xoshiro(1),
            population_size = 3,
            timeout = 60,
        )

        @test result isa PhalconResult
    end

    @testset "A string task that needs a property is solved" begin
        string_grammar = @csgrammar begin
            ntString = "-" | _arg_1
            ntString = concat(ntString, ntString)
            Bool = ntString == ntString
        end
        string_problem = Problem(
            [
                IOExample(Dict(:_arg_1 => x), join([x, x, x, x], "-"))
                    for x in ["a", "bc", "def"]
            ]
        )
        result = phalcon(
            string_problem,
            string_grammar,
            :ntString;
            target_module = @__MODULE__,
            property_types = [:ntString, :Bool],
            rng = Random.Xoshiro(1),
            timeout = 60,
        )

        @test result.solution !== nothing
        @test length(result.properties) >= 1
    end

    @testset "Output-size limit rejects repeated concatenation" begin
        concat_grammar = @csgrammar begin
            ntString = "a" | _arg_1
            ntString = concat(ntString, ntString)
        end

        string_inputs = [Dict(:_arg_1 => "ab")]
        size_problem = Problem([IOExample(string_inputs[1], "abab")])

        # Use the largest extension as the byte budget so initialization keeps
        # every extension, while a longer concatenation exceeds it.
        probe = GeneticIterator(
            concat_grammar,
            :ntString,
            size_problem;
            target_module = @__MODULE__,
            rng = Random.MersenneTwister(7),
            population_size = 10,
            max_extension_cost = 1,
        )
        initialize!(probe)
        output_limit = maximum(
            Base.summarysize(program._val) for program in probe.extensions[:ntString]
        )

        iter = GeneticIterator(
            concat_grammar,
            :ntString,
            size_problem;
            target_module = @__MODULE__,
            rng = Random.MersenneTwister(7),
            population_size = 10,
            max_extension_cost = 1,
            max_output_bytes = output_limit,
        )
        initialize!(iter)

        @test iter.max_output_bytes == output_limit
        @test all(
            Base.summarysize(program._val) <= output_limit
                for program in iter.extensions[:ntString]
        )

        arg = RuleNode(rule_index(concat_grammar, :_arg_1))
        concat_rule = rule_index(concat_grammar, :(concat(ntString, ntString)))
        long_program = RuleNode(concat_rule, [arg, arg])
        for _ in 1:3
            long_program = RuleNode(concat_rule, [long_program, arg])
        end

        with_outputs!(
            iter.interp,
            long_program,
            string_inputs;
            max_output_bytes = iter.max_output_bytes,
        )
        @test only(long_program._val) === nothing
        @test Base.summarysize(Any["ababababab"]) > output_limit
        @test program_cost(iter, long_program) == Inf

        population_size_before = length(iter.population)
        add_to_population!(iter, long_program)
        @test length(iter.population) == population_size_before
        @test all(individual.program != long_program for individual in iter.population)
    end
end

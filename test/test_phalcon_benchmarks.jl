using Test

import Random

import HerbBenchmarks
import Garden.Phalcon: OUTPUT_SYMBOL, Property, enumerate_by_cost, evaluations,
    infer_output_type, output_interpreter, phalcon, property_grammar,
    select_property, with_outputs!
import Herb: AbstractRuleNode, RuleNode, get_children, get_rule, make_interpreter

function tree_contains_rule(node, rule::Int)::Bool
    get_rule(node) == rule && return true
    return any(child -> tree_contains_rule(child, rule), get_children(node))
end

@testset "PHALCON evaluation" begin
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

@testset "Task-specific properties" begin
    @testset "Selection on PBE_SLIA_Track_2019" begin
        B = HerbBenchmarks.PBE_SLIA_Track_2019
        problem = B.problem_11440431
        slia_grammar = B.grammar_11440431
        slia_inputs = [io.in for io in problem.spec]
        slia_targets = [io.out for io in problem.spec]

        output_type = infer_output_type(slia_grammar, :Start)
        @test output_type == :ntString

        slia_property_grammar, slia_output_rule = property_grammar(slia_grammar, output_type)
        slia_interp = output_interpreter(slia_property_grammar; target_module = B)

        function slia_node(type::Symbol, rhs, children = AbstractRuleNode[])
            i = findfirst(
                k -> slia_property_grammar.types[k] == type &&
                    slia_property_grammar.rules[k] == rhs,
                eachindex(slia_property_grammar.rules),
            )
            return RuleNode(i, children)
        end

        slia_outputs(program) = with_outputs!(
            slia_interp, deepcopy(program), slia_inputs
        )._val

        if_rule = findfirst(
            i -> slia_property_grammar.types[i] == :ntString &&
                slia_property_grammar.rules[i] isa Expr &&
                slia_property_grammar.rules[i].head == :if,
            eachindex(slia_property_grammar.rules),
        )

        y = slia_node(:ntString, :_arg_1)
        us = slia_node(:ntString, "US")
        can = slia_node(:ntString, "CAN")
        # substr_cvc takes a zero-based start index and a count.
        zero = slia_node(:ntInt, 0)
        one = slia_node(:ntInt, 1)

        plus = :(ntInt + ntInt)
        three = slia_node(:ntInt, plus, [slia_node(:ntInt, plus, [one, one]), one])
        four = slia_node(:ntInt, plus, [three, one])

        len_y = slia_node(:ntInt, :(len_cvc(ntString)), [y])
        end_us = slia_node(:ntInt, :(ntInt - ntInt), [len_y, three])
        end_can = slia_node(:ntInt, :(ntInt - ntInt), [len_y, four])

        substr = :(substr_cvc(ntString, ntInt, ntInt))
        str_us = slia_node(:ntString, substr, [y, zero, end_us])
        str_can = slia_node(:ntString, substr, [y, zero, end_can])

        suffixof = :(suffixof_cvc(ntString, ntString))
        inner = RuleNode(if_rule, [slia_node(:ntBool, suffixof, [can, y]), str_can, y])
        target_program = RuleNode(
            if_rule,
            [slia_node(:ntBool, suffixof, [us, y]), str_us, inner],
        )

        @test slia_outputs(target_program) == slia_targets

        concat = :(concat_cvc(ntString, ntString))
        sample_programs = [
            slia_node(:ntString, concat, [target_program, us]),
            slia_node(:ntString, concat, [target_program, can]),
        ]
        sample_outputs = [slia_outputs(program) for program in sample_programs]

        slia_costs = [
            isempty(slia_property_grammar.childtypes[r]) ? 0 : 1
                for r in eachindex(slia_property_grammar.rules)
        ]

        selected, selected_evaluations = select_property(
            grammar = slia_property_grammar,
            interp = slia_interp,
            inputs = slia_inputs,
            target_outputs = slia_targets,
            sample_outputs = sample_outputs,
            property_types = [:ntString, :ntInt, :ntBool],
            rule_costs = slia_costs,
            max_evaluations = 10_000,
        )

        @test selected isa Property
        @test tree_contains_rule(selected.program, slia_output_rule)
        @test selected.evaluations <= 10_000
        @test selected_evaluations <= 10_000
    end

    @testset "Scale: firstname_small property grammar" begin
        B = HerbBenchmarks.PBE_SLIA_Track_2019
        problem = B.problem_firstname_small
        slia_grammar = B.grammar_firstname_small
        slia_inputs = [io.in for io in problem.spec]
        slia_targets = Any[io.out for io in problem.spec]

        output_type = infer_output_type(slia_grammar, :Start)
        property_g, _ = property_grammar(slia_grammar, output_type)
        property_interp = output_interpreter(property_g; target_module = B)
        property_costs = [
            isempty(property_g.childtypes[r]) ? 0 : 1
                for r in eachindex(property_g.rules)
        ]

        extended_inputs = Dict{Symbol, Any}[]
        for i in eachindex(slia_inputs)
            push!(
                extended_inputs,
                merge(slia_inputs[i], Dict{Symbol, Any}(OUTPUT_SYMBOL => slia_targets[i])),
            )
        end
        for _ in 1:20
            for i in eachindex(slia_inputs)
                push!(
                    extended_inputs,
                    merge(
                        slia_inputs[i],
                        Dict{Symbol, Any}(OUTPUT_SYMBOL => slia_targets[i]),
                    ),
                )
            end
        end

        enumerator = nothing
        elapsed = @elapsed begin
            enumerator = enumerate_by_cost(
                property_g,
                [:ntString, :ntInt, :ntBool],
                property_interp,
                extended_inputs;
                rule_costs = property_costs,
                max_evaluations = 10_000,
            )
            for _ in enumerator
            end
        end

        @test evaluations(enumerator) == 10_000
        @test elapsed < 120
    end
end

@testset "PHALCON synthesis loop" begin
    @testset "PBE_SLIA_Track_2019 task is solved" begin
        B = HerbBenchmarks.PBE_SLIA_Track_2019
        slia_problem = B.problem_firstname_small
        slia_grammar = B.grammar_firstname_small

        result = phalcon(
            slia_problem,
            slia_grammar,
            :Start;
            target_module = B,
            property_types = [:ntString, :ntInt, :ntBool],
            rng = Random.Xoshiro(42),
            timeout = 60,
        )

        @test result.solution !== nothing

        slia_inputs = [io.in for io in slia_problem.spec]
        slia_targets = [io.out for io in slia_problem.spec]
        slia_evaluator = output_interpreter(slia_grammar; target_module = B)
        @test with_outputs!(
            slia_evaluator, deepcopy(result.solution), slia_inputs
        )._val == slia_targets
    end
end

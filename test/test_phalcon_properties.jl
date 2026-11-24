using Test

import HerbBenchmarks
import Garden.Phalcon: OUTPUT_SYMBOL, Property, enumerate_by_cost, evaluations,
    infer_output_type, output_interpreter, program_interpreter, property_cost,
    property_grammar, select_property, with_outputs!
import Herb: @csgrammar, AbstractRuleNode, Contains, RuleNode, get_children, get_rule

rule_index(grammar, rhs) = findfirst(r -> r == rhs, grammar.rules)

safe_mod(a, b) = b == 0 ? nothing : a % b

function tree_contains_rule(node, rule::Int)::Bool
    get_rule(node) == rule && return true
    return any(child -> tree_contains_rule(child, rule), get_children(node))
end

function extended_inputs(inputs, target_outputs, sample_outputs)
    extended = Dict{Symbol, Any}[]
    for i in eachindex(inputs)
        push!(extended, merge(inputs[i], Dict{Symbol, Any}(OUTPUT_SYMBOL => target_outputs[i])))
    end
    for sample in sample_outputs, i in eachindex(inputs)
        push!(extended, merge(inputs[i], Dict{Symbol, Any}(OUTPUT_SYMBOL => sample[i])))
    end
    return extended
end

function brute_force_agreement(interp, program, inputs, target_outputs, sample_outputs)
    extended = extended_inputs(inputs, target_outputs, sample_outputs)
    values = with_outputs!(interp, deepcopy(program), extended)._val
    n = length(inputs)
    targets = values[1:n]
    agreement = count(j -> values[(j * n + 1):((j + 1) * n)] == targets, 1:length(sample_outputs))
    return targets, agreement
end

@testset "Task-specific properties" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | 2 | _arg_1
        Int = Int + Int
        Int = Int * Int
        Int = safe_mod(Int, Int)
        Bool = Int == Int
    end

    inputs = [Dict(:_arg_1 => x) for x in 1:4]
    target_outputs = Any[2, 4, 6, 8]

    @testset "Property grammar and output type" begin
        original_rules = copy(grammar.rules)
        original_types = copy(grammar.types)
        original_bytype = deepcopy(grammar.bytype)
        original_constraints = copy(grammar.constraints)

        property_g, output_rule = property_grammar(grammar, :Int)

        @test length(property_g.rules) == length(grammar.rules) + 1
        @test output_rule == length(property_g.rules)
        @test property_g.rules[output_rule] === OUTPUT_SYMBOL
        @test property_g.types[output_rule] == :Int
        @test property_g.isterminal[output_rule]
        @test any(c -> c isa Contains && c.rule == output_rule, property_g.constraints)

        @test grammar.rules == original_rules
        @test grammar.types == original_types
        @test grammar.bytype == original_bytype
        @test grammar.constraints == original_constraints
        @test !any(c -> c isa Contains && c.rule == output_rule, grammar.constraints)

        start_grammar = @csgrammar begin
            Start = Int
            Int = 0 | 1 | _arg_1
            Int = Int + Int
        end
        @test infer_output_type(start_grammar, :Start) == :Int
        @test infer_output_type(grammar, :Int) == :Int
        @test infer_output_type(start_grammar, :Int) == :Int
    end

    property_g, output_rule = property_grammar(grammar, :Int)
    property_interp = output_interpreter(property_g; target_module = @__MODULE__)
    property_costs = [
        isempty(property_g.childtypes[r]) ? 0 : 1
            for r in eachindex(property_g.rules)
    ]

    function select_with(
            samples; agreement_threshold = 1, max_evaluations = 10_000,
            deadline = Inf
        )
        return select_property(
            grammar = property_g,
            interp = property_interp,
            inputs = inputs,
            target_outputs = target_outputs,
            sample_outputs = samples,
            property_types = [:Int, :Bool],
            rule_costs = property_costs,
            agreement_threshold = agreement_threshold,
            max_evaluations = max_evaluations,
            deadline = deadline,
        )
    end

    @testset "Selection matches brute-force agreement" begin
        samples = [Any[1, 2, 3, 4], Any[3, 6, 9, 12], Any[2, 3, 4, 5]]
        selected, selected_evaluations = select_with(samples)

        @test selected isa Property
        @test tree_contains_rule(selected.program, output_rule)
        @test selected.agreement == 1
        @test selected_evaluations >= selected.evaluations

        brute_targets, brute_agreement = brute_force_agreement(
            property_interp,
            selected.program,
            inputs,
            target_outputs,
            samples,
        )
        @test selected.target_values == brute_targets
        @test selected.agreement == brute_agreement
    end

    @testset "Agreement threshold returns the first positive candidate" begin
        samples = [Any[1, 2, 3, 4], Any[3, 6, 9, 12], Any[2, 3, 4, 5]]

        selected, _ = select_with(samples; agreement_threshold = length(samples))
        @test selected isa Property
        @test tree_contains_rule(selected.program, output_rule)
        # In the reference enumeration order the Int property `_arg_out %
        # _arg_1` is reached before the Bool property of the same cost.
        @test selected.agreement == 2

        selected_low, _ = select_with(samples; agreement_threshold = 1)
        @test selected_low isa Property
        @test selected_low.agreement == 1
    end

    @testset "Evaluation budget" begin
        samples = [Any[2, 4, 6, 8], Any[2, 4, 6, 8], Any[1, 2, 3, 4]]

        selected, selected_evaluations = select_with(samples; max_evaluations = 6)
        @test selected isa Property
        @test selected.program == RuleNode(output_rule)
        @test selected.agreement == 2
        @test selected.evaluations <= 6
        @test selected_evaluations <= 6

        @test first(select_with(samples; max_evaluations = 1)) === nothing
    end

    @testset "No property search without a budget or a finite property type" begin
        samples = [Any[2, 4, 6, 8], Any[2, 4, 6, 8], Any[1, 2, 3, 4]]

        selected, used = select_with(samples; max_evaluations = 0)
        @test selected === nothing
        @test used == 0

        cyclic = @csgrammar begin
            Int = 0 | 1 | _arg_1
            Int = Int + Int
            A = B
            B = A
        end
        cyclic_property_g, _ = property_grammar(cyclic, :Int)
        cyclic_interp = output_interpreter(
            cyclic_property_g; target_module = @__MODULE__
        )
        cyclic_costs = [
            isempty(cyclic_property_g.childtypes[r]) ? 0 : 1
                for r in eachindex(cyclic_property_g.rules)
        ]

        selected, used = select_property(
            grammar = cyclic_property_g,
            interp = cyclic_interp,
            inputs = inputs,
            target_outputs = target_outputs,
            sample_outputs = samples,
            property_types = [:A],
            rule_costs = cyclic_costs,
            max_evaluations = typemax(Int),
        )
        @test selected === nothing
        @test used == 0
    end

    @testset "Expired deadline returns no property but counts evaluations" begin
        samples = [Any[1, 2, 3, 4], Any[3, 6, 9, 12], Any[2, 3, 4, 5]]

        selected, selected_evaluations = select_with(samples; deadline = time())
        @test selected === nothing
        @test selected_evaluations >= 0
    end

    @testset "Samples identical to the targets" begin
        samples = [copy(target_outputs), copy(target_outputs), copy(target_outputs)]
        selected, _ = select_with(samples; max_evaluations = 100)

        @test selected isa Property
        @test selected.target_values == target_outputs
        @test selected.agreement == length(samples)
    end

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

@testset "Property-based cost" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | 2 | _arg_1
        Int = Int + Int
        Int = Int * Int
    end

    inputs = [Dict(:_arg_1 => x) for x in 1:4]
    target_outputs = Any[2, 4, 6, 8]

    property_g, output_rule = property_grammar(grammar, :Int)
    interp = program_interpreter(property_g; target_module = @__MODULE__)

    identity_property = Property(RuleNode(output_rule), Any[2, 4, 6, 8], 3, 5)

    plus_rule = rule_index(property_g, :(Int + Int))
    double_property = Property(
        RuleNode(plus_rule, [RuleNode(output_rule), RuleNode(output_rule)]),
        Any[4, 8, 12, 16],
        2,
        9,
    )
    properties = [identity_property, double_property]

    @testset "Cost is zero for the target outputs" begin
        cost = property_cost(properties, interp, inputs)
        @test cost(target_outputs) == 0
    end

    @testset "Cost matches a hand count" begin
        cost = property_cost(properties, interp, inputs)
        # identity differs at the fourth example, double differs at the fourth
        @test cost(Any[2, 4, 6, 7]) == 2
        # identity differs everywhere, double differs everywhere
        @test cost(Any[1, 2, 3, 4]) == 8
    end

    @testset "Cost without properties is zero" begin
        cost = property_cost(Property[], interp, inputs)
        @test cost(target_outputs) == 0
        @test cost(Any[1, 2, 3, 4]) == 0
    end
end

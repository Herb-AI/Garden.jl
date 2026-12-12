using Test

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
            deadline = Inf, selected = Property[]
        )
        return select_property(
            grammar = property_g,
            interp = property_interp,
            inputs = inputs,
            target_outputs = target_outputs,
            sample_outputs = samples,
            property_types = [:Int, :Bool],
            rule_costs = property_costs,
            selected = selected,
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

    @testset "A selected property is not selected again" begin
        samples = [Any[1, 2, 3, 4], Any[3, 6, 9, 12], Any[2, 3, 4, 5]]
        first_property, _ = select_with(samples)
        second_property, _ = select_with(samples; selected = [first_property])

        @test second_property isa Property
        @test second_property.program != first_property.program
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

    @testset "A property that throws counts as a disagreement" begin
        div_grammar = @csgrammar begin
            Int = 1 | _arg_1
            Int = div(Int, Int)
        end
        div_property_g, div_output_rule = property_grammar(div_grammar, :Int)
        div_interp = program_interpreter(div_property_g; target_module = @__MODULE__)
        div_rule = rule_index(div_property_g, :(div(Int, Int)))
        # div(1, y): 1 for y = 1, 0 for y = 2, throws for y = 0
        inverse = Property(
            RuleNode(div_rule, [RuleNode(rule_index(div_property_g, 1)), RuleNode(div_output_rule)]),
            Any[1, 0],
            1,
            3,
        )
        div_inputs = [Dict(:_arg_1 => x) for x in 1:2]
        cost = property_cost([inverse], div_interp, div_inputs)
        @test cost(Any[1, 2]) == 0
        @test cost(Any[0, 2]) == 1
        @test cost(Any[0, 0]) == 2
    end

    @testset "Cost without properties is zero" begin
        cost = property_cost(Property[], interp, inputs)
        @test cost(target_outputs) == 0
        @test cost(Any[1, 2, 3, 4]) == 0
    end

    @testset "Cost is memoized per output vector" begin
        function uncached_cost(outputs)
            total = 0
            for property in properties
                for i in eachindex(inputs)
                    extended = merge(
                        inputs[i],
                        Dict{Symbol, Any}(OUTPUT_SYMBOL => outputs[i]),
                    )
                    interp(property.program, extended) !=
                        property.target_values[i] && (total += 1)
                end
            end
            return total
        end

        evaluations = Ref(0)
        counting(program, input) = begin
            evaluations[] += 1
            interp(program, input)
        end
        counted = property_cost(properties, counting, inputs)

        candidates = [
            target_outputs,
            copy(target_outputs),
            Any[2, 4, 6, 7],
            Any[1, 2, 3, 4],
            Any[3, 6, 9, 12],
        ]

        for outputs in candidates
            @test counted(outputs) == uncached_cost(outputs)
        end

        # Each distinct output vector is scored once: the two target vectors
        # share one cache entry and every other candidate has its own.
        @test evaluations[] ==
            length(unique(candidates)) * length(properties) * length(inputs)

        evaluations[] = 0
        for outputs in candidates
            counted(outputs)
        end
        @test evaluations[] == 0
    end
end

using Test

import Garden.Phalcon: _compositions, enumerate_by_cost, evaluations, output_interpreter,
    with_outputs!
import Herb: @csgrammar, BFSIterator, Contains, RuleNode, addconstraint!, freeze_state,
    get_children, get_rule

rule_index(grammar, rhs) = findfirst(r -> r == rhs, grammar.rules)

function node_cost(node, rule_costs::Vector{Int})
    total = rule_costs[get_rule(node)]
    for child in get_children(node)
        total += node_cost(child, rule_costs)
    end
    return total
end

function contains_rule(node, rule::Int)
    get_rule(node) == rule && return true
    return any(child -> contains_rule(child, rule), get_children(node))
end

function brute_force_outputs(grammar, type, interp, inputs, rule_costs, max_cost; keep = _ -> true)
    outputs = Set{Vector{Any}}()
    for program in BFSIterator(grammar, type; max_depth = max_cost + 1)
        frozen = freeze_state(program)
        node_cost(frozen, rule_costs) <= max_cost || continue
        with_outputs!(interp, frozen, inputs)
        keep(frozen._val) || continue
        push!(outputs, frozen._val)
    end
    return outputs
end

@testset "PHALCON enumeration" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | _arg_1
        Int = Int + Int
        Int = Int * Int
    end

    inputs = [Dict{Symbol, Any}(:_arg_1 => k) for k in 1:3]
    interp = output_interpreter(grammar; target_module = @__MODULE__)
    rule_costs = Int[grammar.isterminal[r] ? 0 : 1 for r in eachindex(grammar.rules)]

    @testset "Costs are nondecreasing and outputs are unique" begin
        enumerated = enumerate_by_cost(
            grammar, [:Int], interp, inputs; rule_costs = rule_costs, max_cost = 3
        )
        enumerated_programs = collect(enumerated)

        @test !isempty(enumerated_programs)
        @test issorted(node_cost.(enumerated_programs, Ref(rule_costs)))
        @test all(!isnothing(program._val) for program in enumerated_programs)
        output_vectors = [program._val for program in enumerated_programs]
        @test length(Set(output_vectors)) == length(output_vectors)
        @test evaluations(enumerated) >= length(enumerated_programs)
    end

    @testset "Compositions and terminal costs" begin
        @test _compositions(0, 0) == [Int[]]
        @test isempty(_compositions(1, 0))
        @test isempty(_compositions(5, 0))
        @test isempty(_compositions(-1, 0))
        @test _compositions(3, 1) == [[3]]
        @test isempty(_compositions(-1, 2))
        @test _compositions(0, 2) == [[0, 0]]
        @test _compositions(2, 2) == [[0, 2], [1, 1], [2, 0]]
        compositions = _compositions(4, 3)
        @test all(sum(composition) == 4 for composition in compositions)
        @test length(compositions) == 15

        flat = @csgrammar begin
            Int = 0 | 1 | _arg_1
        end
        flat_interp = output_interpreter(flat; target_module = @__MODULE__)
        flat_costs = zeros(Int, length(flat.rules))
        flat_enum = enumerate_by_cost(
            flat, [:Int], flat_interp, inputs; rule_costs = flat_costs, max_cost = 5
        )
        flat_programs = collect(flat_enum)

        # Each terminal is built once, at cost zero, and not again at every
        # higher cost.
        @test length(flat_programs) == 3
        @test evaluations(flat_enum) == 3
    end

    @testset "Invalid arguments are rejected" begin
        @test_throws ArgumentError enumerate_by_cost(
            grammar, [:Missing], interp, inputs; rule_costs = rule_costs
        )
        @test_throws ArgumentError enumerate_by_cost(
            grammar, Symbol[], interp, inputs; rule_costs = rule_costs
        )
        @test_throws ArgumentError enumerate_by_cost(
            grammar, [:Int], interp, inputs; rule_costs = [0, 0]
        )
        @test_throws ArgumentError enumerate_by_cost(
            grammar, [:Int], interp, inputs; rule_costs = zeros(Int, 5)
        )
        @test_throws ArgumentError enumerate_by_cost(
            grammar, [:Int], interp, inputs;
            rule_costs = rule_costs, max_evaluations = -1
        )
    end

    @testset "Matches brute-force BFS up to cost two" begin
        yielded = Set{Vector{Any}}(
            program._val for program in enumerate_by_cost(
                    grammar, [:Int], interp, inputs; rule_costs = rule_costs, max_cost = 2
                )
        )

        @test yielded == brute_force_outputs(grammar, :Int, interp, inputs, rule_costs, 2)
    end

    @testset "keep filters exactly the rejected outputs" begin
        keep = outputs -> !any(isnothing, outputs) && !any(x -> x == 0, outputs)
        enumerated_programs = collect(
            enumerate_by_cost(
                grammar, [:Int], interp, inputs; rule_costs = rule_costs, max_cost = 2, keep = keep
            )
        )

        @test all(!any(x -> x == 0, program._val) for program in enumerated_programs)
        @test Set{Vector{Any}}(program._val for program in enumerated_programs) ==
            brute_force_outputs(grammar, :Int, interp, inputs, rule_costs, 2; keep = keep)
    end

    @testset "Evaluation budget is never exceeded" begin
        for budget in [0, 1, 5, 17]
            enumerator = enumerate_by_cost(
                grammar, [:Int], interp, inputs;
                rule_costs = rule_costs, max_cost = 6, max_evaluations = budget
            )
            enumerated_programs = collect(enumerator)

            @test evaluations(enumerator) == budget
            @test length(enumerated_programs) <= budget
        end

        unlimited = enumerate_by_cost(
            grammar, [:Int], interp, inputs; rule_costs = rule_costs, max_cost = 2
        )
        enumerated_programs = collect(unlimited)
        @test length(enumerated_programs) > 5
        @test evaluations(unlimited) >= length(enumerated_programs)
    end

    @testset "Cost limit stops mid cost level" begin
        enumerated_programs = collect(
            enumerate_by_cost(
                grammar, [:Int], interp, inputs; rule_costs = rule_costs, max_cost = 0
            )
        )
        @test !isempty(enumerated_programs)
        @test all(node_cost(program, rule_costs) == 0 for program in enumerated_programs)
    end

    @testset "Grammar constraints are respected" begin
        constrained = @csgrammar begin
            Int = 0 | 1 | _arg_1
            Int = Int + Int
            Int = Int * Int
        end
        constrained_interp = output_interpreter(constrained; target_module = @__MODULE__)
        plus = rule_index(constrained, :(Int + Int))
        addconstraint!(constrained, Contains(plus))
        constrained_costs = Int[
            constrained.isterminal[r] ? 0 : 1 for r in eachindex(constrained.rules)
        ]

        enumerated_programs = collect(
            enumerate_by_cost(
                constrained, [:Int], constrained_interp, inputs;
                rule_costs = constrained_costs, max_cost = 3
            )
        )

        @test !isempty(enumerated_programs)
        @test all(contains_rule(program, plus) for program in enumerated_programs)
    end

    @testset "Zero-cost rules are allowed unless they form a type cycle" begin
        zero = @csgrammar begin
            Start = Int
            Int = 0 | 1
            Int = Int + Int
        end
        zero_costs = Int[rule isa Expr ? 1 : 0 for rule in zero.rules]
        zero_interp = output_interpreter(zero; target_module = @__MODULE__)

        enumerated_programs = collect(
            enumerate_by_cost(
                zero, [:Start], zero_interp, inputs;
                rule_costs = zero_costs, max_cost = 1
            )
        )
        @test !isempty(enumerated_programs)
        @test all(
            node_cost(program, zero_costs) <= 1 for program in enumerated_programs
        )

        cyclic = @csgrammar begin
            A = B
            B = A
        end
        cyclic_interp = output_interpreter(cyclic; target_module = @__MODULE__)
        @test_throws ArgumentError enumerate_by_cost(
            cyclic, [:A], cyclic_interp, inputs; rule_costs = [0, 0]
        )
    end

    @testset "Several types are interleaved by cost" begin
        multi = @csgrammar begin
            Int = 0 | 1 | _arg_1
            Int = Int + Int
            Bool = isodd(Int)
            Bool = Bool == Bool
        end
        multi_interp = output_interpreter(multi; target_module = @__MODULE__)
        multi_costs = Int[multi.isterminal[r] ? 0 : 1 for r in eachindex(multi.rules)]
        types = [:Int, :Bool]

        enumerated_programs = collect(
            enumerate_by_cost(
                multi, types, multi_interp, inputs; rule_costs = multi_costs, max_cost = 2
            )
        )
        program_types = [multi.types[get_rule(program)] for program in enumerated_programs]

        @test !isempty(enumerated_programs)
        @test all(type -> type in types, program_types)
        @test Set(program_types) == Set(types)
        @test issorted(node_cost.(enumerated_programs, Ref(multi_costs)))
        @test any(
            program_types[i] != program_types[i + 1] for i in 1:(length(program_types) - 1)
        )

        for type in types
            outputs = Set{Vector{Any}}(
                program._val for (program, program_type) in
                    zip(enumerated_programs, program_types)
                    if program_type == type
            )
            @test outputs ==
                brute_force_outputs(multi, type, multi_interp, inputs, multi_costs, 2)
        end
    end
end

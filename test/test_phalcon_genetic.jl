using Test

import Random

import Garden.Phalcon: GeneticIterator, add_to_population!, initialize!, output_interpreter,
    program_cost, with_outputs!, random_subtree, replace_at_path, crossover, mutate,
    _applicable_mutations, _mutation_replace, _mutation_delete, _mutation_insert,
    _all_subtrees, _inputs, _targets, next_generation!, find_solution!,
    population_outputs, update_cost!
import Garden.Phalcon: Property, program_interpreter, property_cost, property_grammar
import Herb: @csgrammar, IOExample, Problem, RuleNode, get_children, get_rule, return_type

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
        @test all(
            individual.cost == iter.population[1].cost
                for individual in iter.population
        )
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

    @testset "Problem inputs and targets are stored once" begin
        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(3),
            max_extension_cost = 1,
        )
        initialize!(iter)

        @test _inputs(iter) == [io.in for io in problem.spec]
        @test _targets(iter) == [io.out for io in problem.spec]
        @test _inputs(iter) === _inputs(iter)
        @test _targets(iter) === _targets(iter)
        @test iter.inputs === _inputs(iter)
        @test iter.targets === _targets(iter)

        lazy = GeneticIterator(grammar, :Int, problem)
        @test lazy.inputs === nothing
        @test lazy.targets === nothing
        @test _inputs(lazy) == [io.in for io in problem.spec]
        @test _targets(lazy) == [io.out for io in problem.spec]
        @test lazy.inputs !== nothing
        @test lazy.targets !== nothing
    end
end

@testset "PHALCON genetic operators" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | _arg_1
        Int = Int + Int
        Int = Int * Int
        Bool = Int < Int
        Bool = !Bool
    end

    inputs = [Dict(:_arg_1 => k) for k in 1:3]
    problem = Problem([IOExample(input, 1000) for input in inputs])
    iter = GeneticIterator(
        grammar,
        :Int,
        problem;
        rng = Random.MersenneTwister(4),
        max_extension_cost = 1,
        population_size = 50,
    )
    initialize!(iter)

    zero = rule_index(grammar, 0)
    one = rule_index(grammar, 1)
    arg = rule_index(grammar, :_arg_1)
    plus = rule_index(grammar, :(Int + Int))
    times = rule_index(grammar, :(Int * Int))
    less = rule_index(grammar, :(Int < Int))

    function well_typed(node, expected_type)
        return_type(grammar, get_rule(node)) == expected_type || return false
        child_types = grammar.childtypes[get_rule(node)]
        children = get_children(node)
        length(child_types) == length(children) || return false
        return all(
            well_typed(child, child_type)
                for (child, child_type) in zip(children, child_types)
        )
    end

    node_at_path(node, path) = foldl(
        (current, index) -> get_children(current)[index], path; init = node
    )

    leaf(rule) = with_outputs!(iter.interp, RuleNode(rule), inputs)
    branch(rule, children) = with_outputs!(iter.interp, RuleNode(rule, children), inputs)

    function untouched_identity(parent, child)
        parent === child && return true
        parent_children = get_children(parent)
        child_children = get_children(child)
        if get_rule(parent) != get_rule(child) ||
                length(parent_children) != length(child_children)
            return true
        end
        differing = [
            index for index in eachindex(parent_children)
                if !(parent_children[index] === child_children[index])
        ]
        if length(differing) == 1
            return untouched_identity(
                parent_children[differing[1]],
                child_children[differing[1]],
            )
        end
        return true
    end

    re_evaluate(node) = with_outputs!(iter.interp, deepcopy(node), inputs)._val

    a = branch(
        plus,
        [
            branch(times, [leaf(arg), leaf(one)]),
            branch(plus, [leaf(arg), leaf(zero)]),
        ],
    )
    b = branch(
        plus,
        [leaf(arg), branch(times, [leaf(one), leaf(arg)])],
    )
    bool_tree = branch(less, [leaf(arg), leaf(one)])

    @testset "random_subtree returns a node and its path" begin
        chosen = random_subtree(iter, a, node -> get_rule(node) == times)
        @test chosen !== nothing
        subtree, path = chosen
        @test get_rule(subtree) == times
        @test node_at_path(a, path) === subtree

        @test random_subtree(iter, a, _ -> false) === nothing
    end

    @testset "replace_at_path rebuilds only the path" begin
        replacement = leaf(arg)
        result = replace_at_path(iter, a, [1, 2], replacement)

        expected = branch(
            plus,
            [
                branch(times, [leaf(arg), leaf(arg)]),
                branch(plus, [leaf(arg), leaf(zero)]),
            ],
        )
        @test result == expected
        @test result._val == re_evaluate(result)

        @test get_children(result)[2] === get_children(a)[2]
        @test get_children(get_children(result)[1])[1] ===
            get_children(get_children(a)[1])[1]
        @test replace_at_path(iter, a, Int[], replacement) === replacement
    end

    @testset "Produced trees are typed, evaluated and reused correctly" begin
        for _ in 1:100
            mutated = mutate(iter, a)
            @test well_typed(mutated, :Int)
            @test mutated._val == re_evaluate(mutated)
            @test untouched_identity(a, mutated)

            crossed = crossover(iter, a, b)
            @test well_typed(crossed, :Int)
            @test crossed._val == re_evaluate(crossed)
            @test untouched_identity(b, crossed)

            mutated_bool = mutate(iter, bool_tree)
            @test well_typed(mutated_bool, :Bool)
            @test mutated_bool._val == re_evaluate(mutated_bool)
        end
    end

    @testset "Every mutation operation is selected" begin
        @test _applicable_mutations(iter, a) == [:replace, :delete, :insert]
        @test _applicable_mutations(iter, bool_tree) == [:replace, :insert]

        mirror = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(20),
            max_extension_cost = 1,
            population_size = 50,
        )
        initialize!(mirror)
        selection_iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(20),
            max_extension_cost = 1,
            population_size = 50,
        )
        initialize!(selection_iter)

        produced = Set{Symbol}()
        for _ in 1:100
            operations = _applicable_mutations(selection_iter, a)
            operation = rand(mirror.rng, operations)
            expected = if operation == :replace
                _mutation_replace(mirror, a)
            elseif operation == :delete
                _mutation_delete(mirror, a)
            else
                _mutation_insert(mirror, a)
            end
            @test mutate(selection_iter, a) == expected
            push!(produced, operation)
        end
        @test produced == Set([:replace, :delete, :insert])
    end

    @testset "Applicable mutations match a subtree scan" begin
        function reference_operations(program)
            nodes = [node for (node, _) in _all_subtrees(program)]
            operations = Symbol[:replace]
            any(node -> iter.recursive_rules[get_rule(node)], nodes) &&
                push!(operations, :delete)
            any(
                node -> return_type(grammar, get_rule(node)) in iter.recursive_types,
                nodes,
            ) && push!(operations, :insert)
            return operations
        end

        Random.seed!(20240607)
        for _ in 1:50
            program = rand(RuleNode, grammar, :Int, 5)
            with_outputs!(iter.interp, program, inputs)
            @test _applicable_mutations(iter, program) ==
                reference_operations(program)
        end
        @test _applicable_mutations(iter, a) == reference_operations(a)
        @test _applicable_mutations(iter, bool_tree) == reference_operations(bool_tree)
    end

    @testset "Non-recursive trees only use replacement" begin
        flat_grammar = @csgrammar begin
            Int = 0 | 1 | _arg_1
        end
        flat_iter = GeneticIterator(
            flat_grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(5),
            max_extension_cost = 0,
            population_size = 10,
        )
        initialize!(flat_iter)
        flat_tree = flat_iter.extensions[:Int][1]

        @test _applicable_mutations(flat_iter, flat_tree) == [:replace]
        results = Set{RuleNode}()
        for _ in 1:100
            result = mutate(flat_iter, flat_tree)
            @test length(result) == 1
            push!(results, result)
        end
        @test length(results) >= 2
    end
end

@testset "PHALCON genetic generations" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | _arg_1
        Int = Int + Int
        Int = Int * Int
    end

    targets = [2x + 1 for x in 1:5]
    problem = Problem(
        [
            IOExample(Dict(:_arg_1 => x), 2x + 1)
                for x in 1:5
        ]
    )
    cost(outputs) = sum(abs.(outputs .- targets))

    @testset "find_solution! finds 2x + 1" begin
        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(1),
            cost = cost,
            population_size = 20,
            candidate_pool_size = 1000,
            max_extension_cost = 1,
            max_program_size = 50,
            max_generations_without_improvement = 10,
        )
        initialize!(iter)
        solution = find_solution!(iter)

        @test solution !== nothing
        @test solution isa RuleNode
        @test solution._val == targets
        @test iter.population[1].cost == -Inf
    end

    @testset "unreachable targets stop the search" begin
        plus_grammar = @csgrammar begin
            Int = 0 | 1 | _arg_1
            Int = Int + Int
        end
        square_targets = [x * x for x in 1:5]
        square_problem = Problem(
            [
                IOExample(Dict(:_arg_1 => x), x * x)
                    for x in 1:5
            ]
        )
        square_cost(outputs) = sum(abs.(outputs .- square_targets))

        iter = GeneticIterator(
            plus_grammar,
            :Int,
            square_problem;
            rng = Random.MersenneTwister(1),
            cost = square_cost,
            population_size = 20,
            candidate_pool_size = 100,
            max_extension_cost = 1,
            max_program_size = 50,
            max_generations_without_improvement = 3,
        )
        initialize!(iter)

        @test find_solution!(iter) === nothing
        @test iter.population[1].cost > 0
    end

    @testset "update_cost! recomputes or restarts the population" begin
        update_targets = [2x + 1 for x in 1:5]
        update_cost(outputs) = sum(abs.(outputs .- update_targets))

        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(2),
            population_size = 10,
            max_extension_cost = 1,
        )
        initialize!(iter)
        initial_programs = Set(individual.program for individual in iter.population)
        @test population_outputs(iter) ==
            [individual.program._val for individual in iter.population]

        update_cost!(iter, update_cost; restart = false)
        @test Set(individual.program for individual in iter.population) == initial_programs
        @test issorted(iter.population)
        @test all(
            individual.cost == program_cost(iter, individual.program)
                for individual in iter.population
        )

        update_cost!(iter, update_cost; restart = true)
        fresh = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(3),
            cost = update_cost,
            population_size = 10,
            max_extension_cost = 1,
        )
        initialize!(fresh)
        @test length(iter.population) == length(fresh.population)
        @test Set(individual.program for individual in iter.population) ==
            Set(individual.program for individual in fresh.population)
        start_extensions = Set(iter.extensions[:Int])
        @test all(
            individual.program in start_extensions
                for individual in iter.population
        )
    end

    @testset "update_cost! with the property cost" begin
        property_g, output_rule = property_grammar(grammar, :Int)
        property_interp = program_interpreter(property_g; target_module = @__MODULE__)
        inputs_ = [Dict(:_arg_1 => x) for x in 1:5]
        output_property(values) = Property(RuleNode(output_rule), values, 1, 1)
        one_property = [output_property(Any[3, 5, 7, 9, 11])]
        two_properties = [one_property[1], output_property(Any[1, 2, 3, 4, 5])]
        cost_one = property_cost(one_property, property_interp, inputs_)
        cost_two = property_cost(two_properties, property_interp, inputs_)

        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(5),
            population_size = 10,
            max_extension_cost = 1,
        )
        initialize!(iter)
        outputs = population_outputs(iter)
        @test cost_one.(outputs) != cost_two.(outputs)

        update_cost!(iter, cost_one; restart = false)
        update_cost!(iter, cost_two; restart = false)
        fresh_cost = property_cost(two_properties, property_interp, inputs_)
        @test issorted(iter.population)
        @test all(
            individual.cost == fresh_cost(individual.program._val)
                for individual in iter.population
        )
    end

    @testset "iteration yields RuleNodes starting with the initial population" begin
        iter = GeneticIterator(
            grammar,
            :Int,
            problem;
            rng = Random.MersenneTwister(4),
            cost = cost,
            population_size = 10,
            candidate_pool_size = 20,
            max_extension_cost = 1,
            max_generations_without_improvement = 2,
        )
        initialize!(iter)
        initial = [individual.program for individual in iter.population]

        yielded = RuleNode[]
        state = iterate(iter)
        while state !== nothing && length(yielded) < 25
            program, next_state = state
            push!(yielded, program)
            state = iterate(iter, next_state)
        end

        @test length(yielded) >= length(initial)
        @test all(program isa RuleNode for program in yielded)
        @test yielded[1:length(initial)] == initial

        # With a limit of one generation the original yields only the initial
        # population.
        iter.max_generations_without_improvement = 1
        initialize!(iter)
        initial = [individual.program for individual in iter.population]
        @test collect(Iterators.take(iter, 1000)) == initial
    end
end

@testset "PHALCON genetic cost sequence" begin
    grammar = @csgrammar begin
        Int = 0 | 1 | _arg_1
        Int = Int + Int
        Int = Int * Int
    end

    targets = [2x + 1 for x in 1:5]
    problem = Problem([IOExample(Dict(:_arg_1 => x), 2x + 1) for x in 1:5])
    cost(outputs) = sum(abs.(outputs .- targets))

    # Population costs of the initial population and the first five generations
    # for seed 1, computed with the reference implementation of the genetic
    # search on this `2x + 1` task:
    #   initial: [5, 15, 20, 25, 26, 30, 35]
    #   generation 1: [-Inf, 5, 7, 10, 10, 15, 20, 25, 26, 27, 30, 35, 40]
    #   generation 2: [-Inf, 5, 7, 10, 10, 15, 20, 25, 26, 27, 30, 35, 37, 40]
    #   generation 3: the same as generation 2
    #   generation 4: [-Inf, 5, 7, 10, 10, 15, 20, 25, 25, 26, 27, 30, 35, 37,
    #                  40, 77]
    #   generation 5: [-Inf, 5, 5, 7, 10, 10, 15, 15, 15, 20, 25, 25, 26, 27,
    #                  30, 35, 37, 40, 45, 77]
    # The operators draw the random stream in the reference order, so the
    # sequence matches the reference exactly. The search finds the exact
    # solution in the first generation. Julia 1.10 draws a different random
    # stream for the same seed, so there only the ordering is checked.
    iter = GeneticIterator(
        grammar,
        :Int,
        problem;
        rng = Random.MersenneTwister(1),
        cost = cost,
        population_size = 20,
        candidate_pool_size = 1000,
        max_extension_cost = 1,
        max_program_size = 50,
        max_generations_without_improvement = 10,
    )
    initialize!(iter)

    sequence = [[individual.cost for individual in iter.population]]
    for _ in 1:5
        next_generation!(iter)
        push!(sequence, [individual.cost for individual in iter.population])
    end

    @test sequence[1] == [5.0, 15.0, 20.0, 25.0, 26.0, 30.0, 35.0]
    @test all(issorted, sequence)
    @test all(costs[1] == -Inf for costs in sequence[2:end])

    VERSION >= v"1.11" && @test sequence == [
        [5.0, 15.0, 20.0, 25.0, 26.0, 30.0, 35.0],
        [-Inf, 5.0, 7.0, 10.0, 10.0, 15.0, 20.0, 25.0, 26.0, 27.0, 30.0, 35.0, 40.0],
        [-Inf, 5.0, 7.0, 10.0, 10.0, 15.0, 20.0, 25.0, 26.0, 27.0, 30.0, 35.0, 37.0, 40.0],
        [-Inf, 5.0, 7.0, 10.0, 10.0, 15.0, 20.0, 25.0, 26.0, 27.0, 30.0, 35.0, 37.0, 40.0],
        [-Inf, 5.0, 7.0, 10.0, 10.0, 15.0, 20.0, 25.0, 25.0, 26.0, 27.0, 30.0, 35.0, 37.0, 40.0, 77.0],
        [-Inf, 5.0, 5.0, 7.0, 10.0, 10.0, 15.0, 15.0, 15.0, 20.0, 25.0, 25.0, 26.0, 27.0, 30.0, 35.0, 37.0, 40.0, 45.0, 77.0],
    ]
end

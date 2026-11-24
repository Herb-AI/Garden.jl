using Test

import Random

import Garden.Phalcon: GeneticIterator, add_to_population!, initialize!, output_interpreter,
    program_cost, with_outputs!, random_subtree, replace_at_path, crossover, mutate,
    _applicable_mutations, _mutation_replace, _mutation_delete, _mutation_insert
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

"""
    PhalconResult

The result of one [`phalcon`](@ref) call.

`solution` is the synthesized program or `nothing` when none was found,
`properties` holds the properties that guided the search, and
`failed_property_searches` counts the property searches that found no property.
`programs_evaluated` and `properties_evaluated` count the programs constructed
by the genetic search and the property search, `iterations` counts the passes of
the main loop, and `time` is the wall time of the call in seconds.
"""
struct PhalconResult
    solution::Union{RuleNode, Nothing}
    properties::Vector{Property}
    failed_property_searches::Int
    programs_evaluated::Int
    properties_evaluated::Int
    iterations::Int
    time::Float64
end

"""
    $(TYPEDSIGNATURES)

Synthesize a program for `problem` by alternating genetic search with property
selection.

The genetic search uses `grammar` and `start`, while the properties are
programs of the same grammar extended with an output rule and are typed by
`property_types`. The call stops when a solution is found, when the property
limits are reached, or when `timeout` seconds have elapsed.

The defaults follow the experiments of the PHALCON paper: a population of 100
and no limit on the number of properties. Without that limit a search on a task
it cannot solve only stops at `timeout`, which is unlimited by default, so pass
a `timeout` or a finite `max_properties`.

`rule_costs` defaults to one for every rule whose right-hand side is an `Expr`
and zero otherwise. `timeout` is a number of seconds; internally all deadlines
are `time()` values. Property programs are limited to `max_output_bytes` bytes
per complete output vector, 21 MiB by default.

Building the interpreters compiles code, which takes about a second per
grammar. Callers that run many searches on the same grammar can build them once
and pass them: `interp` is the rule-local interpreter of `grammar`, and for the
property grammar returned by [`property_grammar`](@ref) `property_interp` is the
rule-local interpreter used by the property search and `property_program_interp`
the whole-program interpreter from [`program_interpreter`](@ref) used by the
property cost. Otherwise they are built inside the call and count towards its
time.
"""
function phalcon(
        problem::Problem,
        grammar::AbstractGrammar,
        start::Symbol;
        target_module::Module,
        property_types::Vector{Symbol},
        rule_costs::Union{Nothing, Vector{Int}} = nothing,
        rng::AbstractRNG = default_rng(),
        population_size = 100,
        candidate_pool_size = 2000,
        max_generations_without_improvement = 10,
        max_extension_cost = 1,
        max_program_size = 50,
        max_properties = typemax(Int),
        max_property_evaluations = 10_000,
        agreement_threshold = 1,
        restart_on_property = true,
        max_output_bytes = 21 * 1024^2,
        timeout = Inf,
        interp = nothing,
        property_interp = nothing,
        property_program_interp = nothing,
    )::PhalconResult
    started = time()
    deadline = started + timeout

    if isnothing(rule_costs)
        rule_costs = Int[grammar.rules[r] isa Expr ? 1 : 0 for r in eachindex(grammar.rules)]
    end

    output_type = infer_output_type(grammar, start)
    property_g, _ = property_grammar(grammar, output_type)
    if isnothing(property_program_interp)
        property_program_interp = program_interpreter(property_g; target_module = target_module)
    end
    property_rule_costs = vcat(rule_costs, 0)

    iter = GeneticIterator(
        grammar,
        start,
        problem;
        target_module = target_module,
        rng = rng,
        cost = outputs -> 0,
        rule_costs = rule_costs,
        population_size = population_size,
        candidate_pool_size = candidate_pool_size,
        max_generations_without_improvement = max_generations_without_improvement,
        max_extension_cost = max_extension_cost,
        max_program_size = max_program_size,
        interp = interp,
    )
    initialize!(iter)

    inputs = [io.in for io in problem.spec]
    target_outputs = [io.out for io in problem.spec]

    properties = Property[]
    failed_property_searches = 0
    properties_evaluated = 0
    iterations = 0
    solution = nothing

    while time() < deadline
        iterations += 1

        solution = find_solution!(iter; deadline = deadline)
        solution === nothing || break
        time() >= deadline && break

        if max_property_evaluations == 0 ||
                length(properties) + failed_property_searches >= max_properties
            break
        end

        # Built on first use, as in the original: a task solved by the first
        # genetic search never needs it.
        if isnothing(property_interp)
            property_interp = output_interpreter(property_g; target_module = target_module)
        end

        property, used_evaluations = select_property(
            grammar = property_g,
            interp = property_interp,
            inputs = inputs,
            target_outputs = target_outputs,
            sample_outputs = population_outputs(iter),
            property_types = property_types,
            rule_costs = property_rule_costs,
            selected = properties,
            agreement_threshold = agreement_threshold,
            max_evaluations = max_property_evaluations,
            max_output_bytes = max_output_bytes,
            deadline = deadline,
        )
        properties_evaluated += used_evaluations
        time() >= deadline && break

        if property === nothing
            failed_property_searches += 1
        else
            push!(properties, property)
        end

        update_cost!(
            iter,
            property_cost(properties, property_program_interp, inputs);
            restart = restart_on_property,
        )
    end

    return PhalconResult(
        solution,
        properties,
        failed_property_searches,
        iter.programs_evaluated,
        properties_evaluated,
        iterations,
        time() - started,
    )
end

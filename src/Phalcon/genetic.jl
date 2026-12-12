"""
    Individual(program::RuleNode, cost::Float64)

One member of a genetic-search population: a program and its cost.

Individuals are ordered by increasing cost and then by increasing program size.
"""
struct Individual
    program::RuleNode
    cost::Float64
end

function Base.isless(a::Individual, b::Individual)
    if a.cost == b.cost
        return length(a.program) < length(b.program)
    end
    return a.cost < b.cost
end

Base.@doc """
    GeneticIterator(grammar, start_symbol, problem; kwargs...)

Genetic-programming iterator that maintains a population of output-diverse
programs ordered by a caller-supplied cost function.

Call [`initialize!`](@ref) before searching: it builds the interpreter, the
extensions of every grammar type and the initial population.
[`add_to_population!`](@ref) admits new candidates, and the operators in
`genetic_operators.jl` derive new programs from existing ones.
""" GeneticIterator
@programiterator mutable GeneticIterator(
    problem::Problem,
    target_module::Module = Main,
    rng::AbstractRNG = default_rng(),
    cost::Function = outputs -> 0,
    rule_costs::Vector{Int} = Int[],
    population_size::Int = 20,
    candidate_pool_size::Int = 2000,
    max_generations_without_improvement::Int = 10,
    max_extension_cost::Int = 1,
    max_program_size::Int = 50,
    max_output_bytes::Int = 1024^2,
    restart_on_cost_change::Bool = true,
    interp::Any = nothing,
    population::Vector{Individual} = Individual[],
    extensions::Dict{Symbol, Vector{RuleNode}} = Dict{Symbol, Vector{RuleNode}}(),
    programs_evaluated::Int = 0,
    recursive_rules::Vector{Bool} = Bool[],
    recursive_types::Set{Symbol} = Set{Symbol}(),
    inputs::Any = nothing,
    targets::Any = nothing,
)

"""
    $(TYPEDSIGNATURES)

Return the target outputs of the iterator's problem, in specification order.

The vector is built on first use and then reused.
"""
function _targets(iter::GeneticIterator)
    targets = iter.targets
    targets === nothing || return targets
    targets = [io.out for io in iter.problem.spec]
    iter.targets = targets
    return targets
end

"""
    $(TYPEDSIGNATURES)

Return the types that occur in `grammar`, each type once and in grammar order.
"""
function _grammar_types(grammar::AbstractGrammar)::Vector{Symbol}
    types = Symbol[]
    for type in grammar.types
        type === nothing && continue
        push!(types, type)
    end
    return unique(types)
end

"""
    $(TYPEDSIGNATURES)

Return the cost of the outputs stored in `node`.

A program without outputs or with a failing output has cost `Inf`, an exact
solution has cost `-Inf`, and every other program is scored by the iterator's
cost function. Every node was already evaluated with the iterator's
`max_output_bytes`, so a node that exceeded that limit has only `nothing`
outputs.
"""
function program_cost(iter::GeneticIterator, node::RuleNode)::Float64
    outputs = node._val
    outputs isa AbstractVector || return Inf
    for output in outputs
        isnothing(output) && return Inf
    end
    outputs == _targets(iter) && return -Inf
    return Float64(iter.cost(outputs))
end

"""
    $(TYPEDSIGNATURES)

Return the cost by which the population is ordered, for an individual or for a
bare cost, so that a population search needs no array of costs.
"""
_population_cost(individual::Individual) = individual.cost
_population_cost(cost::Real) = cost

"""
    $(TYPEDSIGNATURES)

Offer one program to the population and return `nothing`.

The candidate is rejected when it fails, exceeds the program-size limit, or is
strictly worse than the current worst member of a full population. Otherwise it
is inserted after every equal individual, replacing a larger equal-cost program
with the same outputs when possible.
"""
function add_to_population!(iter::GeneticIterator, node::RuleNode; count::Bool = true)
    if count
        iter.programs_evaluated += 1
    end

    cost = program_cost(iter, node)
    cost == Inf && return nothing
    length(node) > iter.max_program_size && return nothing

    individual = Individual(node, cost)

    if length(iter.population) >= iter.population_size &&
            !isempty(iter.population) &&
            individual > iter.population[end]
        return nothing
    end

    first_index = searchsortedfirst(iter.population, cost; by = _population_cost)
    last_index = searchsortedlast(iter.population, cost; by = _population_cost)

    if first_index <= last_index
        for i in first_index:last_index
            existing = iter.population[i]

            existing.program == node && return nothing

            if existing.program._val == node._val
                if individual < existing
                    deleteat!(iter.population, i)
                    insert!(
                        iter.population,
                        searchsortedlast(iter.population, individual) + 1,
                        individual,
                    )
                end
                return nothing
            end
        end
    end

    index = searchsortedlast(iter.population, individual)
    insert!(iter.population, index + 1, individual)
    if length(iter.population) > iter.population_size
        pop!(iter.population)
    end
    return nothing
end

"""
    $(TYPEDSIGNATURES)

Prepare the iterator for search.

Builds the interpreter when none was supplied, fills the default rule costs,
computes the recursive rules, enumerates the extensions of every grammar type in
one bank in grammar order up to `max_extension_cost`, and fills the population
with the extensions of the starting symbol. Throws an `ArgumentError` when a
type has no extension within the configured cost.
"""
function initialize!(iter::GeneticIterator)
    grammar = get_grammar(iter)

    if isnothing(iter.interp)
        iter.interp = output_interpreter(grammar; target_module = iter.target_module)
    end

    if isempty(iter.rule_costs)
        iter.rule_costs = Int[
            grammar.rules[rule] isa Expr ? 1 : 0
                for rule in eachindex(grammar.rules)
        ]
    end

    iter.recursive_rules = Bool[]
    for rule in eachindex(grammar.rules)
        recursive = grammar.rules[rule] === nothing ? false :
            return_type(grammar, rule) in grammar.childtypes[rule]
        push!(iter.recursive_rules, recursive)
    end
    iter.recursive_types = Set{Symbol}()
    for rule in eachindex(iter.recursive_rules)
        iter.recursive_rules[rule] || continue
        push!(iter.recursive_types, return_type(grammar, rule))
    end

    inputs = [io.in for io in iter.problem.spec]
    iter.inputs = inputs
    iter.targets = [io.out for io in iter.problem.spec]
    types = _grammar_types(grammar)
    empty!(iter.extensions)

    enumerator = enumerate_by_cost(
        grammar,
        types,
        iter.interp,
        inputs;
        rule_costs = iter.rule_costs,
        max_cost = iter.max_extension_cost,
        keep = _no_failing_output,
        max_output_bytes = iter.max_output_bytes,
        max_node_output_bytes = iter.max_output_bytes,
    )

    for extension in enumerator
        type = return_type(grammar, get_rule(extension))
        push!(get!(iter.extensions, type, RuleNode[]), extension)

        if type == get_starting_symbol(iter)
            add_to_population!(iter, extension; count = false)
        end
    end
    iter.programs_evaluated += evaluations(enumerator)

    for type in types
        isempty(get(iter.extensions, type, RuleNode[])) && throw(
            ArgumentError(
                "No extensions of type $type within the maximum extension cost",
            )
        )
    end

    return iter
end

"""
    $(TYPEDSIGNATURES)

Initialize the iterator when it has not been prepared yet.
"""
function _ensure_initialized!(iter::GeneticIterator)
    if isnothing(iter.interp) || isempty(iter.extensions)
        initialize!(iter)
    end
    return iter
end

"""
    $(TYPEDSIGNATURES)

Return the sum of the costs of all population members.
"""
function _total_cost(iter::GeneticIterator)::Float64
    return sum(individual.cost for individual in iter.population; init = 0.0)
end

"""
    $(TYPEDSIGNATURES)

Create one generation from the current population.

Parents are drawn uniformly with replacement from the members larger than one
node, or from the whole population when there are none. For every batch, two
mutations, one crossover and one mutation of that crossover are offered to the
population. All four children are added before the stop conditions are
checked. The deadline is checked before the batch and after the first three
children; when it expires, the rest of that batch is neither built nor added.
"""
function next_generation!(
        iter::GeneticIterator;
        deadline::Float64 = Inf
    )
    pool = [
        individual for individual in iter.population
            if length(individual.program) > 1
    ]
    isempty(pool) && (pool = iter.population)

    rounds = cld(iter.candidate_pool_size, 4)
    for _ in 1:rounds
        time() >= deadline && return iter

        p1 = rand(iter.rng, pool).program
        p2 = rand(iter.rng, pool).program

        c1 = mutate(iter, p1)
        time() >= deadline && return iter
        c2 = mutate(iter, p2)
        time() >= deadline && return iter
        c3 = crossover(iter, p1, p2)
        time() >= deadline && return iter
        c4 = mutate(iter, c3)

        add_to_population!(iter, c1)
        add_to_population!(iter, c2)
        add_to_population!(iter, c3)
        add_to_population!(iter, c4)

        !isempty(iter.population) && iter.population[1].cost == -Inf && return iter
        length(iter.population) == iter.population_size &&
            iter.population[end].cost == 0 && return iter
    end
    return iter
end

"""
    $(TYPEDSIGNATURES)

Search for an exact solution by repeatedly building new generations.

Returns the best program when its cost is `-Inf`, and `nothing` when the total
population cost is zero, when the total cost has not changed for
`max_generations_without_improvement` generations, or when the deadline
expires. The deadline is a `time()` value and is checked before every batch and
between the children of a batch.
"""
function find_solution!(
        iter::GeneticIterator;
        deadline::Float64 = Inf
    )::Union{RuleNode, Nothing}
    _ensure_initialized!(iter)
    time() >= deadline && return nothing

    if !isempty(iter.population) && iter.population[1].cost == -Inf
        return iter.population[1].program
    end

    previous_total = _total_cost(iter)
    stagnant = 0

    while stagnant < iter.max_generations_without_improvement
        next_generation!(iter; deadline)

        if !isempty(iter.population) && iter.population[1].cost == -Inf
            return iter.population[1].program
        end

        total = _total_cost(iter)
        if total == previous_total
            stagnant += 1
        else
            stagnant = 0
            previous_total = total
        end

        total == 0 && return nothing
    end

    return nothing
end

"""
    $(TYPEDSIGNATURES)

Return the output vectors of the population, best member first.
"""
function population_outputs(iter::GeneticIterator)
    return [individual.program._val for individual in iter.population]
end

"""
    $(TYPEDSIGNATURES)

Replace the cost function of the iterator.

When `restart` is true the population is filled again from the starting
extensions. Otherwise every member keeps its program, gets a new cost and the
population is sorted again.
"""
function update_cost!(
        iter::GeneticIterator,
        cost;
        restart::Bool = iter.restart_on_cost_change
    )
    _ensure_initialized!(iter)
    iter.cost = cost

    if restart
        empty!(iter.population)
        for node in iter.extensions[get_starting_symbol(iter)]
            add_to_population!(iter, node; count = false)
        end
    else
        for i in eachindex(iter.population)
            individual = iter.population[i]
            iter.population[i] = Individual(
                individual.program,
                program_cost(iter, individual.program),
            )
        end
        sort!(iter.population)
    end

    return iter
end

"""
    GeneticGenerationState

Iteration state for [`GeneticIterator`](@ref): the next population index, the
previous total cost and the number of generations without improvement.
"""
struct GeneticGenerationState
    index::Int
    previous_total::Float64
    stagnant::Int
end

function _iterate_generation(iter::GeneticIterator, state::GeneticGenerationState)
    index = state.index
    previous_total = state.previous_total
    stagnant = state.stagnant

    while true
        if index <= length(iter.population)
            program = iter.population[index].program
            return program, GeneticGenerationState(index + 1, previous_total, stagnant)
        end

        # The last n population totals, counting the initial population, are
        # equal: stop before building another generation, as the original does.
        stagnant >= iter.max_generations_without_improvement - 1 && return nothing

        next_generation!(iter)
        total = _total_cost(iter)
        if total == previous_total
            stagnant += 1
        else
            stagnant = 0
            previous_total = total
        end
        index = 1
    end
    return
end

"""
    $(TYPEDSIGNATURES)

Yield the population programs generation by generation, starting with the
initial population.

Iteration stops after a generation when the total population cost of the last
`max_generations_without_improvement` generations, counting the initial
population, is the same. This differs from [`find_solution!`](@ref), which
follows the original's synthesis loop instead.
"""
function Base.iterate(iter::GeneticIterator)
    _ensure_initialized!(iter)
    state = GeneticGenerationState(1, _total_cost(iter), 0)
    return _iterate_generation(iter, state)
end

function Base.iterate(iter::GeneticIterator, state::GeneticGenerationState)
    return _iterate_generation(iter, state)
end

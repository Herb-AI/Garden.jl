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
)

"""
    $(TYPEDSIGNATURES)

Return the target outputs of the iterator's problem, in specification order.
"""
function _targets(iter::GeneticIterator)
    return [io.out for io in iter.problem.spec]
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

    first_index = searchsortedfirst([entry.cost for entry in iter.population], cost)
    last_index = searchsortedlast([entry.cost for entry in iter.population], cost)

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

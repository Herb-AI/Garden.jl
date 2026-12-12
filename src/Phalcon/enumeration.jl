import Herb.HerbConstraints: check_tree

"""
Private exception used to end the enumeration when the evaluation budget is
spent.
"""
struct EvaluationBudgetExhausted <: Exception end

"""
Seed of [`_hash_outputs`](@ref), the same as in the original implementation.
"""
const _HASH_SEED = hash("DON'T PANIC")

"""
    $(TYPEDSIGNATURES)

Hash an output vector element by element, matching the observational
equivalence key of the original implementation.
"""
function _hash_outputs(outputs)::UInt64
    h = _HASH_SEED
    for output in outputs
        h = hash(output, h)
    end
    return h
end

"""
    BucketCursor

Cursor over the not yet built programs of one `(type, cost)` bucket.
"""
mutable struct BucketCursor
    candidates::Any
    state::Union{Nothing, Some, Missing}
end

"""
    OutputBank

A bottom-up bank that groups evaluated programs by return type and integer cost.

The cost of a program is the sum of the rule costs of all its nodes. Programs
are constructed lazily with [`programs`](@ref), and only one program per
distinct output vector per return type is kept.

A rule with children may cost zero, as in the SyGuS `Start = ntString` rule. A
cycle of types through zero-cost rules makes the enumeration recursive without
progress and is rejected with an `ArgumentError`.

Grammar constraints are ignored by the bank itself; [`enumerate_by_cost`](@ref)
filters them when yielding programs.

`max_evaluations` bounds the number of programs the bank constructs. Once it is
reached, the bank stops building programs, even in the middle of a cost level,
and enumeration ends.
"""
mutable struct OutputBank
    grammar::AbstractGrammar
    interp::Any
    inputs::Any
    rule_costs::Vector{Int}
    keep::Function
    max_output_bytes::Int
    max_node_output_bytes::Int
    programs::Dict{Symbol, Dict{Int, Vector{RuleNode}}}
    seen_outputs::Dict{Symbol, Set{UInt64}}
    cursors::Dict{Tuple{Symbol, Int}, BucketCursor}
    evaluation_count::Int
    max_evaluations::Int
end

"""
    $(TYPEDSIGNATURES)

Return the return types of the zero-cost rules of `grammar` that have children
as a directed graph.
"""
function _zero_cost_edges(
        grammar::AbstractGrammar,
        rule_costs::Vector{Int}
    )::Dict{Symbol, Vector{Symbol}}
    edges = Dict{Symbol, Vector{Symbol}}()
    for rule in eachindex(rule_costs)
        grammar.rules[rule] === nothing && continue
        rule_costs[rule] == 0 || continue
        isempty(grammar.childtypes[rule]) && continue
        children = get!(edges, grammar.types[rule], Symbol[])
        append!(children, grammar.childtypes[rule])
    end
    return edges
end

"""
    $(TYPEDSIGNATURES)

Throw an `ArgumentError` when the zero-cost rules of `grammar` form a cycle of
types.
"""
function _reject_zero_cost_cycles!(
        grammar::AbstractGrammar,
        rule_costs::Vector{Int}
    )::Nothing
    edges = _zero_cost_edges(grammar, rule_costs)
    visiting = Set{Symbol}()
    visited = Set{Symbol}()

    function visit(type::Symbol)
        type in visited && return nothing
        type in visiting &&
            throw(ArgumentError("Zero-cost rules form a cycle of types through $type"))
        push!(visiting, type)
        for child in get(edges, type, Symbol[])
            visit(child)
        end
        delete!(visiting, type)
        push!(visited, type)
        return nothing
    end

    for type in keys(edges)
        visit(type)
    end
    return nothing
end

"""
    $(TYPEDSIGNATURES)

Return true when `outputs` contains no `nothing`.
"""
function _no_failing_output(outputs)::Bool
    for output in outputs
        isnothing(output) && return false
    end
    return true
end

"""
    $(TYPEDSIGNATURES)

Create an output bank for `grammar` that evaluates programs with `interp` on
`inputs` and rejects output vectors for which `keep` returns false.

A constructed program whose complete output vector exceeds `max_output_bytes`
is dropped before `keep` and before observational equivalence, as in the
original implementation. `max_node_output_bytes` is the limit applied to one
rule evaluation; exceeding it turns every element of that node's output into
`nothing`.
"""
function OutputBank(
        grammar::AbstractGrammar,
        interp,
        inputs::AbstractVector;
        rule_costs::Vector{Int},
        keep::Function = _no_failing_output,
        max_evaluations::Int = typemax(Int),
        max_output_bytes::Int = 1024^2,
        max_node_output_bytes::Int = typemax(Int),
    )::OutputBank
    max_evaluations >= 0 || throw(ArgumentError("max_evaluations must be nonnegative"))
    max_output_bytes >= 0 || throw(ArgumentError("max_output_bytes must be nonnegative"))
    length(rule_costs) == length(grammar.rules) ||
        throw(ArgumentError("Expected one rule cost per grammar rule"))

    for rule in eachindex(rule_costs)
        rule_costs[rule] >= 0 ||
            throw(ArgumentError("Rule cost must be nonnegative, got $(rule_costs[rule]) for rule $rule"))
    end
    _reject_zero_cost_cycles!(grammar, rule_costs)

    return OutputBank(
        grammar,
        interp,
        collect(inputs),
        rule_costs,
        keep,
        max_output_bytes,
        max_node_output_bytes,
        Dict{Symbol, Dict{Int, Vector{RuleNode}}}(),
        Dict{Symbol, Set{UInt64}}(),
        Dict{Tuple{Symbol, Int}, BucketCursor}(),
        0,
        max_evaluations,
    )
end

"""
    $(TYPEDSIGNATURES)

Return every vector of `n` nonnegative integers that sums to `total`, in the
order of the original implementation.

A rule without children has `n == 0`, and then `[[]]` is returned only when
`total == 0`, so a terminal is built once, at its own cost, instead of at every
higher cost where observational equivalence rejects it anyway.
"""
function _compositions(total::Int, n::Int)::Vector{Vector{Int}}
    total < 0 && return Vector{Vector{Int}}()
    n == 0 && return total == 0 ? [Int[]] : Vector{Vector{Int}}()
    n == 1 && return [[total]]

    result = Vector{Vector{Int}}()
    for first in 0:total
        for rest in _compositions(total - first, n - 1)
            push!(result, vcat(first, rest))
        end
    end
    return result
end

"""
    $(TYPEDSIGNATURES)

Throw [`EvaluationBudgetExhausted`](@ref) when the bank may not construct
another program.
"""
function _check_budget(bank::OutputBank)::Nothing
    bank.evaluation_count >= bank.max_evaluations && throw(EvaluationBudgetExhausted())
    return nothing
end

"""
    $(TYPEDSIGNATURES)

Evaluate one rule application for the bank, drop it when its output vector
exceeds the bank limit, apply `keep`, and reject an output vector that was seen
before for this type.
"""
function _assemble(
        bank::OutputBank,
        rule::Int,
        children::Vector{RuleNode}
    )::Union{Nothing, RuleNode}
    _check_budget(bank)
    bank.evaluation_count += 1

    node = RuleNode(rule, children)
    outputs = evaluate_node!(
        bank.interp,
        node,
        bank.inputs;
        max_output_bytes = bank.max_node_output_bytes,
    )
    _exceeds_output_limit(outputs, bank.max_output_bytes) && return nothing
    bank.keep(outputs) || return nothing

    type = bank.grammar.types[rule]
    signature = _hash_outputs(outputs)
    seen = get!(bank.seen_outputs, type, Set{UInt64}())
    signature in seen && return nothing
    push!(seen, signature)
    return node
end

"""
    $(TYPEDSIGNATURES)

Return the product iterators of the child pools of one rule.

All child pools of all cost compositions are completed before the first parent
of the rule is assembled, so the first-seen output deduplication follows the
original discovery order.
"""
function _products(
        bank::OutputBank,
        types::Vector{Symbol},
        total_cost::Int
    )::Vector{Any}
    return Any[
        Iterators.product(
            [programs(bank, type, cost) for (type, cost) in zip(types, costs)]...
        )
            for costs in _compositions(total_cost, length(types))
    ]
end

"""
    $(TYPEDSIGNATURES)

Return the lazy candidate iterator of one `(type, cost)` bucket.
"""
function _candidates(bank::OutputBank, type::Symbol, cost::Int)
    grammar = bank.grammar
    return Iterators.filter(
        !isnothing,
        (
            _assemble(bank, rule, RuleNode[children...])
                for (rule, rule_type) in enumerate(grammar.types) if rule_type == type
                for children in Iterators.flatten(
                    _products(
                        bank,
                        grammar.childtypes[rule],
                        cost - bank.rule_costs[rule],
                    )
                )
        )
    )
end

"""
    $(TYPEDSIGNATURES)

Return the bucket of `type` at `cost`, creating a cursor when the bucket is
requested for the first time.
"""
function _bucket(bank::OutputBank, type::Symbol, cost::Int)::Vector{RuleNode}
    by_cost = get!(bank.programs, type, Dict{Int, Vector{RuleNode}}())
    return get!(by_cost, cost) do
        bank.cursors[(type, cost)] = BucketCursor(_candidates(bank, type, cost), nothing)
        RuleNode[]
    end
end

"""
    $(TYPEDSIGNATURES)

Advance `cursor` by one program and append it to `kept`, or return `nothing`
when the candidates are exhausted.
"""
function _advance_cursor!(
        cursor::BucketCursor,
        kept::Vector{RuleNode}
    )::Union{Nothing, RuleNode}
    state = cursor.state
    state === missing && return nothing

    next = state === nothing ?
        iterate(cursor.candidates) :
        iterate(cursor.candidates, something(state))
    if next === nothing
        cursor.state = missing
        return nothing
    end

    program, next_state = next
    push!(kept, program)
    cursor.state = Some(next_state)
    return program
end

"""
    $(TYPEDSIGNATURES)

Build one more program of the bucket at `key`, or return `nothing` when the
bucket is complete.
"""
function _advance_bucket!(
        bank::OutputBank,
        key::Tuple{Symbol, Int},
        kept::Vector{RuleNode}
    )::Union{Nothing, RuleNode}
    cursor = get(bank.cursors, key, nothing)
    cursor === nothing && return nothing
    program = _advance_cursor!(cursor, kept)
    program === nothing && delete!(bank.cursors, key)
    return program
end

"""
    $(TYPEDSIGNATURES)

Return every kept program of root type `type` with exactly cost `cost`.

The bucket is completed in full, which is how a bucket needed as a child pool
behaves in the original enumeration.
"""
function programs(bank::OutputBank, type::Symbol, cost::Int)::Vector{RuleNode}
    cost < 0 && return RuleNode[]

    key = (type, cost)
    kept = _bucket(bank, type, cost)
    while _advance_bucket!(bank, key, kept) !== nothing
    end
    return kept
end

"""
    CostEnumerator

Lazy iterator over programs of any root type in `types`, in nondecreasing cost
order, as produced by [`enumerate_by_cost`](@ref).

The bucket being iterated is built one program at a time, so a budget that runs
out in the middle of a cost level still yields everything built before it.
"""
struct CostEnumerator
    bank::OutputBank
    types::Vector{Symbol}
    max_cost::Int
end

Base.IteratorSize(::Type{CostEnumerator}) = Base.SizeUnknown()
Base.eltype(::Type{CostEnumerator}) = RuleNode

"""
    $(TYPEDSIGNATURES)

Return a lazy iterator over programs whose root type is one of `types`, in
nondecreasing cost order.

The cost of a program is the sum of `rule_costs` over all of its nodes, so
terminals with cost 0 are free and rules with children may also be free. The
programs are evaluated on `inputs` with the rule-local interpreter `interp`
from [`output_interpreter`](@ref), and the outputs of every program are stored
in its `_val` field. Only one program per distinct output vector per type is
yielded, and a program is yielded only when it satisfies every grammar
constraint.

The HerbSearch cost-based bottom-up iterator is not used because its `combine`
materializes every child combination of the bank in a queue before evaluating
anything. A property search on a SyGuS string task with a 10,000-evaluation
budget then ran for more than ten minutes and used 5.8 GB, while this lazy bank
completes it in seconds.

# Keyword Arguments
- `rule_costs::Vector{Int}`: cost of every rule of `grammar`; it must have one
  entry per rule. Rules with children may cost zero, but a cycle of types
  through zero-cost rules is rejected.
- `max_cost = Inf`: programs above this cost are not yielded. Without a cost
  limit or an evaluation budget, an enumeration of an exhausted grammar does not
  terminate.
- `max_evaluations::Int = typemax(Int)`: maximum number of programs that may be
  constructed; the enumeration ends as soon as the budget is spent.
- `keep::Function = _ -> true`: programs whose output vector fails `keep` do not
  enter the bank and are never yielded.
- `max_output_bytes::Int = 1024^2`: a program whose complete output vector
  exceeds this many bytes is dropped before `keep` and deduplication.
- `max_node_output_bytes::Int = typemax(Int)`: a rule evaluation whose result
  exceeds this many bytes produces `nothing` for every example.

# Returns
A [`CostEnumerator`](@ref). Use [`evaluations`](@ref) to inspect how many
programs it evaluated.
"""
function enumerate_by_cost(
        grammar::AbstractGrammar,
        types::Vector{Symbol},
        interp,
        inputs::AbstractVector;
        rule_costs::Vector{Int},
        max_cost::Real = Inf,
        max_evaluations::Int = typemax(Int),
        keep::Function = _ -> true,
        max_output_bytes::Int = 1024^2,
        max_node_output_bytes::Int = typemax(Int),
    )::CostEnumerator
    isempty(types) && throw(ArgumentError("At least one type is required"))

    for type in types
        haskey(grammar.bytype, type) ||
            throw(ArgumentError("Type $type does not occur in the grammar"))
    end

    bank = OutputBank(
        grammar,
        interp,
        inputs;
        rule_costs = rule_costs,
        keep = keep,
        max_evaluations = max_evaluations,
        max_output_bytes = max_output_bytes,
        max_node_output_bytes = max_node_output_bytes,
    )

    cost_limit = isinf(max_cost) ? typemax(Int) : floor(Int, max_cost)

    return CostEnumerator(bank, copy(types), cost_limit)
end

"""
    $(TYPEDSIGNATURES)

Return the number of programs the enumerator has evaluated so far.
"""
evaluations(enumerator::CostEnumerator)::Int = evaluations(enumerator.bank)

"""
    $(TYPEDSIGNATURES)

Return the number of programs the bank has constructed so far, including
programs that were rejected by `keep` or by observational equivalence.
"""
evaluations(bank::OutputBank)::Int = bank.evaluation_count

"""
    $(TYPEDSIGNATURES)

Return true when `program` satisfies every grammar constraint of `bank`.
"""
function _satisfies_constraints(bank::OutputBank, program::RuleNode)::Bool
    for constraint in bank.grammar.constraints
        check_tree(constraint, program) || return false
    end
    return true
end

"""
    CostEnumeratorState

Iteration state for [`CostEnumerator`](@ref): the current cost, the index of
the current type and the index of the next program of that type and cost.
"""
struct CostEnumeratorState
    cost::Int
    type_index::Int
    program_index::Int
end

"""
    $(TYPEDSIGNATURES)

Advance `enumerator` from `state` and return the next program with its new
state, or `nothing` when the enumeration is finished.
"""
function _iterate_bank(enumerator::CostEnumerator, state::CostEnumeratorState)
    bank = enumerator.bank
    cost = state.cost
    type_index = state.type_index
    program_index = state.program_index

    while cost <= enumerator.max_cost
        key = (enumerator.types[type_index], cost)
        candidates = _bucket(bank, key[1], cost)
        if program_index > length(candidates)
            _advance_bucket!(bank, key, candidates)
        end

        if program_index > length(candidates)
            program_index = 1
            type_index += 1
            if type_index > length(enumerator.types)
                cost == enumerator.max_cost && return nothing
                type_index = 1
                cost += 1
            end
            continue
        end

        program = candidates[program_index]
        program_index += 1
        _satisfies_constraints(bank, program) || continue
        return program, CostEnumeratorState(cost, type_index, program_index)
    end

    return nothing
end

function Base.iterate(enumerator::CostEnumerator)
    try
        return _iterate_bank(enumerator, CostEnumeratorState(0, 1, 1))
    catch err
        err isa EvaluationBudgetExhausted || rethrow()
        return nothing
    end
end

function Base.iterate(enumerator::CostEnumerator, state::CostEnumeratorState)
    try
        return _iterate_bank(enumerator, state)
    catch err
        err isa EvaluationBudgetExhausted || rethrow()
        return nothing
    end
end

"""
    OUTPUT_SYMBOL

The terminal symbol that stands for a program's output inside a property program.
"""
const OUTPUT_SYMBOL = :_arg_out

"""
    $(TYPEDSIGNATURES)

Return the output type of a grammar whose start symbol is `start`.

When `start` has exactly one rule and that rule is a reference to another type,
for example `Start = ntString`, the referenced type is returned. Otherwise
`start` itself is returned.
"""
function infer_output_type(grammar::AbstractGrammar, start::Symbol)::Symbol
    rules = get(grammar.bytype, start, Int[])
    length(rules) == 1 || return start

    rhs = grammar.rules[rules[1]]
    rhs isa Symbol || return start
    rhs in grammar.types && return rhs

    return start
end

"""
    $(TYPEDSIGNATURES)

Return a copy of `grammar` with the single rule `output_type = _arg_out` added,
together with the index of that rule.

A [`Contains`](@ref) constraint on the new rule is added to the copy, so that
enumeration only produces programs that use the output symbol. The input
grammar is not modified.
"""
function property_grammar(
        grammar::AbstractGrammar,
        output_type::Symbol
    )::Tuple{AbstractGrammar, Int}
    extended = deepcopy(grammar)
    add_rule!(extended, :($output_type = $OUTPUT_SYMBOL))

    output_rule = findlast(
        i -> extended.types[i] == output_type && extended.rules[i] === OUTPUT_SYMBOL,
        eachindex(extended.rules),
    )
    output_rule === nothing && error("The output rule could not be added to the grammar")
    addconstraint!(extended, Contains(output_rule))

    return extended, output_rule
end

"""
    Property

A property program together with its target values, the number of sample
programs it agrees with, and the number of evaluations when it was found.
"""
struct Property
    program::RuleNode
    target_values::Vector
    agreement::Int
    evaluations::Int
end

"""
    $(TYPEDSIGNATURES)

Return a new program with the same rules as `node` but without cached outputs.
"""
function _fresh_rulenode(node::RuleNode)::RuleNode
    children = AbstractRuleNode[
        _fresh_rulenode(_as_rulenode(child)) for child in get_children(node)
    ]
    return RuleNode(get_rule(node), children)
end

"""
    $(TYPEDSIGNATURES)

Return true when one of `property_types` has a finite expression in `grammar`.

A type is productive when it has a rule whose child types are all productive, so
a terminal type is productive. An unbounded search over a grammar without a
productive property type would never find a candidate.
"""
function _has_property_expressions(
        grammar::AbstractGrammar,
        property_types::Vector{Symbol}
    )::Bool
    productive = Set{Symbol}()
    while true
        previous_size = length(productive)
        for (type, children) in zip(grammar.types, grammar.childtypes)
            isnothing(type) && continue
            all(in(productive), children) && push!(productive, type)
        end
        any(in(productive), property_types) && return true
        length(productive) == previous_size && return false
    end
    return
end

"""
    $(TYPEDSIGNATURES)

Select the property of `grammar` that the fewest sample programs agree with,
but at least one.

The target outputs and every sample output are paired with the inputs by
extending each input with the output symbol. Programs are enumerated on these
extended inputs in cost order. For every candidate, the first `n` outputs are
its target values and the following blocks of `n` outputs are its values for
the samples. The first program that agrees with between one and
`agreement_threshold` samples is returned immediately. Otherwise the program
with the lowest positive agreement is returned once `max_evaluations` is
reached or the enumeration ends. When the deadline expires no property is
returned. The deadline is a `time()` value and is checked once per candidate.

Candidates equal to a program in `selected` are skipped, so a property is never
selected twice.

The search returns `(nothing, 0)` without enumerating when `max_evaluations` is
zero, or when no property type has a finite expression.

The complete output vector of a property candidate may not exceed
`max_output_bytes` bytes; a candidate that does is dropped before selection and
deduplication. Property programs use 21 MiB by default.

The second element of the result is the number of programs the property search
evaluated, which is reported even when no property is found.
"""
function select_property(;
        grammar::AbstractGrammar,
        interp,
        inputs::Vector,
        target_outputs::Vector,
        sample_outputs::Vector{<:AbstractVector},
        property_types::Vector{Symbol},
        rule_costs::Vector{Int},
        selected::Vector{Property} = Property[],
        agreement_threshold::Int = 1,
        max_evaluations::Int = 10_000,
        max_output_bytes::Int = 21 * 1024^2,
        deadline::Float64 = Inf,
    )::Tuple{Union{Property, Nothing}, Int}
    max_evaluations >= 0 || throw(ArgumentError("max_evaluations must be nonnegative"))
    max_evaluations == 0 && return (nothing, 0)
    _has_property_expressions(grammar, property_types) || return (nothing, 0)

    n = length(inputs)
    sample_count = length(sample_outputs)

    extended_inputs = Vector{Dict{Symbol, Any}}(undef, n * (sample_count + 1))
    for i in 1:n
        extended_inputs[i] = merge(
            inputs[i],
            Dict{Symbol, Any}(OUTPUT_SYMBOL => target_outputs[i]),
        )
    end
    for j in 1:sample_count
        for i in 1:n
            extended_inputs[j * n + i] = merge(
                inputs[i],
                Dict{Symbol, Any}(OUTPUT_SYMBOL => sample_outputs[j][i]),
            )
        end
    end

    enumerator = enumerate_by_cost(
        grammar,
        property_types,
        interp,
        extended_inputs;
        rule_costs = rule_costs,
        max_evaluations = max_evaluations,
        keep = _ -> true,
        max_output_bytes = max_output_bytes,
    )

    best = nothing
    for candidate in enumerator
        time() >= deadline && return (nothing, evaluations(enumerator))
        any(property -> property.program == candidate, selected) && continue

        outputs = candidate._val
        target_values = outputs[1:n]

        agreement = 0
        for j in 1:sample_count
            sample_values = outputs[(j * n + 1):((j + 1) * n)]
            sample_values == target_values && (agreement += 1)
        end

        if 1 <= agreement <= agreement_threshold
            return (
                Property(
                    _fresh_rulenode(candidate),
                    target_values,
                    agreement,
                    evaluations(enumerator),
                ),
                evaluations(enumerator),
            )
        elseif agreement > 0 && (best === nothing || agreement < best.agreement)
            best = Property(
                _fresh_rulenode(candidate),
                target_values,
                agreement,
                evaluations(enumerator),
            )
        end
    end

    return (best, evaluations(enumerator))
end

"""
    $(TYPEDSIGNATURES)

Return a cost function that counts, over all properties and all examples, how
often a property's value differs from its target value when the candidate
outputs are substituted for the output symbol.

`interp` evaluates a complete program on one input dictionary, as built by
[`program_interpreter`](@ref) for the property grammar. The extended inputs are
built once per distinct output vector. A property that throws on a candidate
output counts as a disagreement. The cost is always zero when `properties` is
empty.

The cost depends only on the output vector, so it is memoized in a cache that
belongs to the returned function. A new function is built for every property
set, so a cache is never reused after the properties change. The cache
assumes two things. Output vectors are never mutated after evaluation (outputs
are replaced, not changed in place), since a vector is its own key. And outputs
that are `isequal` get the same cost: this does not hold when one vector mixes
values like `1`, `1.0` and `true` and a property tells them apart.
"""
function property_cost(
        properties::Vector{Property},
        interp,
        inputs::Vector
    )::Function
    isempty(properties) && return _ -> 0
    cache = Dict{AbstractVector, Int}()

    function cost(outputs::AbstractVector)::Int
        cached = get(cache, outputs, nothing)
        cached === nothing || return cached

        extended_inputs = Vector{Dict{Symbol, Any}}(undef, length(inputs))
        for i in eachindex(inputs)
            extended_inputs[i] = merge(
                inputs[i],
                Dict{Symbol, Any}(OUTPUT_SYMBOL => outputs[i]),
            )
        end

        total = 0
        for property in properties
            for i in eachindex(inputs)
                value = try
                    interp(property.program, extended_inputs[i])
                catch err
                    err isa InterruptException && rethrow()
                    nothing
                end
                # A property that throws on a candidate output disagrees with it.
                value != property.target_values[i] && (total += 1)
            end
        end
        cache[outputs] = total
        return total
    end

    return cost
end

"""
    $(TYPEDSIGNATURES)

Return an interpreter that evaluates one rule at a time on the already
evaluated outputs of its children.

The rule functions are compiled into `target_module`, which is also where the
program-level functions are cached, so the module must be the one that defines
the primitives used by the grammar.
"""
function output_interpreter(grammar::AbstractGrammar; target_module::Module)
    return make_rule_interpreter(grammar; target_module, cache_module = target_module)
end

"""
    $(TYPEDSIGNATURES)

Return an interpreter that evaluates a complete program on one input
dictionary, as `interp(program, input)`.

It keeps no outputs in the program, so one program can be evaluated many times
without copying it. The primitives of the grammar are resolved in
`target_module`; the generated code lives in HerbInterpret, its default place,
so `target_module` does not need to import HerbCore.
"""
function program_interpreter(grammar::AbstractGrammar; target_module::Module)
    return make_interpreter(grammar; target_module)
end

"""
Bytes charged for the array descriptor and the memory header by
[`_output_size_bound`](@ref).
"""
const _OUTPUT_BOUND_HEADER = 64

"""
Bytes charged for the header of one string by [`_output_size_bound`](@ref).
"""
const _OUTPUT_BOUND_STRING_HEADER = 16

"""
    $(TYPEDSIGNATURES)

Return an upper bound on the memory footprint of `outputs` in bytes, the
quantity `Base.summarysize` returns, or `nothing` when no bound can be given
cheaply.

The bound is exact for arrays of inline values and charges every string
separately, so shared strings are overcounted. It is therefore only used to
accept an output vector: when the bound exceeds a limit, `Base.summarysize`
makes the decision. Only `Array`s of `Nothing`, of another isbits type, of an
isbits union, or of `String` have a bound; every other value returns `nothing`.
The bound and `Base.summarysize` both use the array storage, so a vector whose
storage is smaller or larger than its length is handled correctly.
"""
function _output_size_bound(outputs)
    return nothing
end

function _output_size_bound(outputs::Array)
    element_type = eltype(outputs)
    strings = element_type === String
    # Isbits unions are left out too: from Julia 1.11 on, sizeof(::Memory) does
    # not count their per-element type selector byte.
    if !strings && !isbitstype(element_type)
        return nothing
    end
    # The array descriptor and the memory header are a few tens of bytes. Charge
    # a generous constant instead of relying on their exact layout.
    hasfield(typeof(outputs), :ref) || return nothing
    storage = getfield(getfield(outputs, :ref), :mem)::Memory

    bound = _OUTPUT_BOUND_HEADER + sizeof(storage)
    if strings
        for i in eachindex(outputs)
            isassigned(outputs, i) || continue
            bound += _OUTPUT_BOUND_STRING_HEADER + sizeof(outputs[i])
        end
    end
    return bound
end

"""
    $(TYPEDSIGNATURES)

Return true when `outputs` exceeds `limit` bytes, as `Base.summarysize` counts
them.

[`_output_size_bound`](@ref) settles the common cases without traversing the
output vector; `Base.summarysize` decides only when the bound is inconclusive.
"""
function _exceeds_output_limit(outputs, limit::Int)::Bool
    bound = _output_size_bound(outputs)
    bound !== nothing && bound <= limit && return false
    return Base.summarysize(outputs) > limit
end

"""
    $(TYPEDSIGNATURES)

Evaluate `node` on every example in `inputs` and store the result in its `_val`
field.

Every child of `node` must have been evaluated before. The rule is evaluated
for all examples in one batch. When that batch throws, the rule is evaluated
example by example and an example that throws gets the output `nothing`, so a
primitive that fails on some inputs only rejects the programs that use it
there. Interrupts are not caught.

When the complete result exceeds `max_output_bytes` bytes, every element of the
result becomes `nothing`, as in the original implementation.
"""
function evaluate_node!(
        interp,
        node::RuleNode,
        inputs::AbstractVector;
        max_output_bytes::Int = typemax(Int),
    )::Vector
    rule = get_rule(node)
    children = get_children(node)
    child_values = AbstractVector[_as_rulenode(child)._val for child in children]

    result = try
        interp(rule, child_values, inputs)::Vector
    catch err
        err isa InterruptException && rethrow()
        _evaluate_examples(interp, rule, child_values, inputs)
    end

    if max_output_bytes < typemax(Int) && _exceeds_output_limit(result, max_output_bytes)
        result = fill(nothing, length(result))
    end

    node._val = result
    return result
end

"""
    $(TYPEDSIGNATURES)

Evaluate `rule` separately on every example, with `nothing` as the output of an
example on which it throws.
"""
function _evaluate_examples(
        interp,
        rule::Int,
        child_values::Vector{AbstractVector},
        inputs::AbstractVector,
    )::Vector
    result = Vector{Any}(undef, length(inputs))
    for i in eachindex(inputs)
        example_children = AbstractVector[values[i:i] for values in child_values]
        result[i] = try
            only(interp(rule, example_children, inputs[i:i]))
        catch err
            err isa InterruptException && rethrow()
            nothing
        end
    end
    return result
end

"""
    $(TYPEDSIGNATURES)

Fill the `_val` field of every node of `program`, children before their
parents, and return `program`.
"""
function with_outputs!(
        interp,
        program::RuleNode,
        inputs::AbstractVector;
        max_output_bytes::Int = typemax(Int),
    )::RuleNode
    _fill_outputs!(interp, program, inputs; max_output_bytes)
    return program
end

"""
    $(TYPEDSIGNATURES)

Recursively evaluate the subtree rooted at `node`, children first.
"""
function _fill_outputs!(
        interp,
        node::RuleNode,
        inputs::AbstractVector;
        max_output_bytes::Int = typemax(Int),
    )::Nothing
    for child in get_children(node)
        _fill_outputs!(
            interp,
            _as_rulenode(child),
            inputs;
            max_output_bytes,
        )
    end

    evaluate_node!(interp, node, inputs; max_output_bytes)
    return nothing
end

"""
    $(TYPEDSIGNATURES)

Return `node` as a `RuleNode`, rejecting holes because they have no output.
"""
function _as_rulenode(node::AbstractRuleNode)
    node isa RuleNode && return node
    throw(ArgumentError("A program must not contain holes"))
end

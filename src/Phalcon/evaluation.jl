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
    $(TYPEDSIGNATURES)

Evaluate `node` on every example in `inputs` and store the result in its `_val`
field.

Every child of `node` must have been evaluated before. The rule is evaluated
for all examples in one batch, and an exception from the rule propagates.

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

    result = interp(rule, child_values, inputs)::Vector

    if max_output_bytes < typemax(Int) && Base.summarysize(result) > max_output_bytes
        result = fill(nothing, length(result))
    end

    node._val = result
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

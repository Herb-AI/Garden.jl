"""
    $(TYPEDSIGNATURES)

Return the input dictionaries of the iterator's problem, in specification order.

The vector is built on first use and then reused.
"""
function _inputs(iter::GeneticIterator)
    inputs = iter.inputs
    inputs === nothing || return inputs
    inputs = [io.in for io in iter.problem.spec]
    iter.inputs = inputs
    return inputs
end

"""
    $(TYPEDSIGNATURES)

Build a node from children that are already evaluated, evaluate the node itself
on the problem inputs and return it.
"""
function _build_node(
        iter::GeneticIterator,
        rule::Int,
        children::Vector{<:AbstractRuleNode}
    )::RuleNode
    node = RuleNode(rule, children)
    evaluate_node!(
        iter.interp,
        node,
        _inputs(iter);
        max_output_bytes = iter.max_output_bytes,
    )
    return node
end

"""
    $(TYPEDSIGNATURES)

Append every subtree of `node` to `found` together with its path from the root.

The path is a vector of child indices.
"""
function _collect_subtrees!(
        found::Vector{Tuple{RuleNode, Vector{Int}}},
        node::RuleNode,
        path::Vector{Int}
    )
    push!(found, (node, copy(path)))
    for (index, child) in enumerate(get_children(node))
        push!(path, index)
        _collect_subtrees!(found, _as_rulenode(child), path)
        pop!(path)
    end
    return found
end

"""
    $(TYPEDSIGNATURES)

Return every subtree of `node` together with its path from the root.
"""
function _all_subtrees(node::RuleNode)::Vector{Tuple{RuleNode, Vector{Int}}}
    return _collect_subtrees!(Tuple{RuleNode, Vector{Int}}[], node, Int[])
end

"""
    $(TYPEDSIGNATURES)

Count the nodes of the subtree rooted at `node` for which `allowed` returns
true.
"""
function _allowed_count(node::RuleNode, allowed::Function)::Int
    count = allowed(node) ? 1 : 0
    for child in get_children(node)
        count += _allowed_count(_as_rulenode(child), allowed)
    end
    return count
end

"""
    $(TYPEDSIGNATURES)

Choose uniformly one subtree of `node` for which `allowed` returns true and
return it with its path from the root, or `nothing` when no subtree is allowed.

The choice descends recursively and consumes the random stream in the same
order as the original implementation: at every node, the root and the children
are weighted by the number of allowed nodes they contain and one index is
sampled with `StatsBase.sample`.
"""
function random_subtree(
        iter::GeneticIterator,
        node::RuleNode,
        allowed::Function
    )::Union{Nothing, Tuple{RuleNode, Vector{Int}}}
    children = get_children(node)

    program_weight = allowed(node) ? 1 : 0
    child_weights = Int[
        _allowed_count(_as_rulenode(child), allowed) for child in children
    ]
    weights = Int[program_weight; child_weights]
    all(iszero, weights) && return nothing

    index = sample(iter.rng, 0:length(children), Weights(weights))
    index == 0 && return node, Int[]

    subtree, path = random_subtree(iter, _as_rulenode(children[index]), allowed)
    return subtree, Int[index; path]
end

"""
    $(TYPEDSIGNATURES)

Return a copy of `node` in which the subtree at `path` is replaced by
`replacement`.

Only the ancestors on the path are rebuilt and evaluated again; all other
subtrees are reused unchanged.
"""
function replace_at_path(
        iter::GeneticIterator,
        node::RuleNode,
        path::Vector{Int},
        replacement::RuleNode
    )::RuleNode
    isempty(path) && return replacement

    children = copy(get_children(node))
    child = _as_rulenode(children[path[1]])
    children[path[1]] = replace_at_path(iter, child, path[2:end], replacement)
    return _build_node(iter, get_rule(node), children)
end

"""
    $(TYPEDSIGNATURES)

Replace a random node of `b` with a random subtree of `a` of the same type.

The chosen subtree of `a` is one whose type also occurs in `b`.
"""
function crossover(iter::GeneticIterator, a::RuleNode, b::RuleNode)::RuleNode
    grammar = get_grammar(iter)
    b_types = Set(
        return_type(grammar, get_rule(node)) for (node, _) in _all_subtrees(b)
    )

    chosen = random_subtree(
        iter, a, node -> return_type(grammar, get_rule(node)) in b_types
    )
    chosen === nothing && return b
    subtree, _ = chosen

    type = return_type(grammar, get_rule(subtree))
    removed = random_subtree(
        iter, b, node -> return_type(grammar, get_rule(node)) == type
    )
    removed === nothing && return b
    _, path = removed
    return replace_at_path(iter, b, path, subtree)
end

"""
    $(TYPEDSIGNATURES)

Replace a random node of `program` by a random extension of its type.
"""
function _mutation_replace(iter::GeneticIterator, program::RuleNode)::RuleNode
    grammar = get_grammar(iter)
    chosen = random_subtree(iter, program, _ -> true)
    chosen === nothing && return program
    node, path = chosen
    type = return_type(grammar, get_rule(node))
    replacement = rand(iter.rng, iter.extensions[type])
    return replace_at_path(iter, program, path, replacement)
end

"""
    $(TYPEDSIGNATURES)

Replace a random node with a recursive rule by one of its children of the same
type.
"""
function _mutation_delete(iter::GeneticIterator, program::RuleNode)::RuleNode
    grammar = get_grammar(iter)
    chosen = random_subtree(
        iter, program, node -> iter.recursive_rules[get_rule(node)]
    )
    chosen === nothing && return program
    node, path = chosen
    type = return_type(grammar, get_rule(node))
    replacement = rand(
        iter.rng,
        [
            child for child in get_children(node)
                if return_type(grammar, get_rule(child)) == type
        ],
    )
    return replace_at_path(iter, program, path, _as_rulenode(replacement))
end

"""
    $(TYPEDSIGNATURES)

Wrap a random node of a recursive type in a random recursive rule of that type,
filling the other child positions with random extensions.
"""
function _mutation_insert(iter::GeneticIterator, program::RuleNode)::RuleNode
    grammar = get_grammar(iter)
    chosen = random_subtree(
        iter,
        program,
        node -> return_type(grammar, get_rule(node)) in iter.recursive_types,
    )
    chosen === nothing && return program
    node, path = chosen
    type = return_type(grammar, get_rule(node))

    rule = rand(
        iter.rng,
        [
            rule for (rule, rule_type) in enumerate(grammar.types)
                if iter.recursive_rules[rule] && rule_type == type
        ],
    )
    position = rand(
        iter.rng,
        [
            index for (index, child_type) in enumerate(grammar.childtypes[rule])
                if child_type == type
        ],
    )

    child_types = grammar.childtypes[rule]
    children = RuleNode[
        index == position ? node : rand(iter.rng, iter.extensions[child_type])
            for (index, child_type) in enumerate(child_types)
    ]
    inserted = _build_node(iter, rule, children)
    return replace_at_path(iter, program, path, inserted)
end

"""
    $(TYPEDSIGNATURES)

Return the mutation operations that apply to `program`, in the order
`:replace`, `:delete`, `:insert`.
"""
function _applicable_mutations(
        iter::GeneticIterator,
        program::RuleNode
    )::Vector{Symbol}
    grammar = get_grammar(iter)

    deletable = false
    insertable = false
    pending = RuleNode[program]
    while !isempty(pending) && !(deletable && insertable)
        node = pop!(pending)
        deletable |= iter.recursive_rules[get_rule(node)]
        insertable |= return_type(grammar, get_rule(node)) in iter.recursive_types
        for child in get_children(node)
            push!(pending, _as_rulenode(child))
        end
    end

    operations = Symbol[:replace]
    deletable && push!(operations, :delete)
    insertable && push!(operations, :insert)
    return operations
end

"""
    $(TYPEDSIGNATURES)

Return a mutation of `program`.

One of the applicable operations is chosen uniformly: replacing a random node,
deleting a recursive node, or inserting a recursive rule around a node of a
recursive type.
"""
function mutate(iter::GeneticIterator, program::RuleNode)::RuleNode
    operation = rand(iter.rng, _applicable_mutations(iter, program))
    if operation == :replace
        return _mutation_replace(iter, program)
    elseif operation == :delete
        return _mutation_delete(iter, program)
    end
    return _mutation_insert(iter, program)
end

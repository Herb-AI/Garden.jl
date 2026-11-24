"""
PHALCON, a program synthesizer that alternates genetic search with the
selection of task-specific properties, after Rasing (2026). See the README of
this module for the design and the known differences from the original.
"""
module Phalcon

import DocStringExtensions: TYPEDSIGNATURES
import Herb: AbstractGrammar, AbstractRuleNode, Contains, ContextSensitiveGrammar,
    GenericSolver, Problem, RuleNode, Solver, get_children, get_grammar,
    get_rule, get_starting_symbol, return_type, @programiterator
import Herb.HerbGrammar: add_rule!, addconstraint!
import Herb.HerbInterpret: make_interpreter, make_rule_interpreter
import Herb.HerbSearch
import Random: AbstractRNG, default_rng
import StatsBase: Weights, sample

include("evaluation.jl")
include("enumeration.jl")
include("properties.jl")
include("genetic.jl")
include("genetic_operators.jl")
include("method.jl")

end

"""
PHALCON, a program synthesizer that alternates genetic search with the
selection of task-specific properties, after Rasing (2026). See the README of
this module for the design and the known differences from the original.
"""
module Phalcon

import DocStringExtensions: TYPEDSIGNATURES
import Herb: AbstractGrammar, AbstractRuleNode, Contains, ContextSensitiveGrammar,
    RuleNode, get_children, get_rule
import Herb.HerbGrammar: add_rule!, addconstraint!
import Herb.HerbInterpret: make_interpreter, make_rule_interpreter

include("evaluation.jl")
include("enumeration.jl")
include("properties.jl")

end

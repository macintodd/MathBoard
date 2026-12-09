//
//  GraphCalculatorExpressionResolver.swift
//  MathBoardCore - GraphCalculator module
//
//  Desmos-style row interpretation for the native graph calculator.
//

import Foundation
import Calculator

struct GraphCalculatorResolvedRow: Identifiable, Equatable {
    let index: Int
    let source: String
    let plot: GraphCalculatorPlot?
    let displayValue: String?
    let errorMessage: String?

    var id: Int { index }
    var isEmpty: Bool { source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isValid: Bool { errorMessage == nil }

    var plotExpression: String? {
        switch plot {
        case .curve(let expression, _), .yRelation(let expression, _, _), .xRelation(let expression, _, _), .curveX(let expression, _), .implicitRelation(let expression, _):
            return expression
        case .point(let x, let y):
            return "(\(x),\(y))"
        case nil:
            return nil
        }
    }
}

enum GraphCalculatorPlot: Equatable {
    case curve(String, GraphCalculatorPlotRestrictions)
    case yRelation(String, GraphCalculatorYRelation, GraphCalculatorPlotRestrictions)
    case xRelation(String, GraphCalculatorXRelation, GraphCalculatorPlotRestrictions)
    case curveX(String, GraphCalculatorPlotRestrictions)
    case implicitRelation(String, GraphCalculatorPlotRestrictions)
    case point(Double, Double)
}

struct GraphCalculatorPlotRestrictions: Equatable {
    static let unrestricted = GraphCalculatorPlotRestrictions(conditions: [])

    var conditions: [GraphCalculatorPlotRestrictionCondition]

    var isEmpty: Bool { conditions.isEmpty }

    func allows(x: Double, y: Double) -> Bool {
        conditions.allSatisfy { $0.allows(x: x, y: y) }
    }
}

struct GraphCalculatorPlotRestrictionCondition: Equatable {
    enum Variable: String, Equatable {
        case x
        case y
    }

    enum Relation: Equatable {
        case lessThan
        case lessThanOrEqual
        case greaterThan
        case greaterThanOrEqual

        var inverted: Relation {
            switch self {
            case .lessThan: return .greaterThan
            case .lessThanOrEqual: return .greaterThanOrEqual
            case .greaterThan: return .lessThan
            case .greaterThanOrEqual: return .lessThanOrEqual
            }
        }
    }

    var variable: Variable
    var relation: Relation
    var value: Double

    func allows(x: Double, y: Double) -> Bool {
        let candidate = variable == .x ? x : y
        switch relation {
        case .lessThan:
            return candidate < value
        case .lessThanOrEqual:
            return candidate <= value
        case .greaterThan:
            return candidate > value
        case .greaterThanOrEqual:
            return candidate >= value
        }
    }
}

enum GraphCalculatorYRelation: Equatable {
    case equal
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual

    var shadesBelow: Bool? {
        switch self {
        case .equal: return nil
        case .lessThan, .lessThanOrEqual: return true
        case .greaterThan, .greaterThanOrEqual: return false
        }
    }

    var isStrict: Bool {
        switch self {
        case .lessThan, .greaterThan: return true
        case .equal, .lessThanOrEqual, .greaterThanOrEqual: return false
        }
    }
}

enum GraphCalculatorXRelation: Equatable {
    case equal
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual

    var shadesLeft: Bool? {
        switch self {
        case .equal: return nil
        case .lessThan, .lessThanOrEqual: return true
        case .greaterThan, .greaterThanOrEqual: return false
        }
    }

    var isStrict: Bool {
        switch self {
        case .lessThan, .greaterThan: return true
        case .equal, .lessThanOrEqual, .greaterThanOrEqual: return false
        }
    }
}

enum GraphCalculatorExpressionResolver {
    private struct FunctionDefinitionContext {
        let definitions: [String: FunctionDefinition]
        let errors: [Int: String]
    }

    static func resolveRows(
        expressions: [GraphEquation],
        engine: CalculatorEngine,
        variableValues: [String: Double] = [:],
        sliderCandidateNames: Set<String> = []
    ) -> [GraphCalculatorResolvedRow] {
        let definitionContext = functionDefinitionContext(from: expressions)
        let scalarValues = scalarVariableValues(in: expressions, engine: engine, variableValues: variableValues, definitionContext: definitionContext)
        let effectiveVariableValues = variableValues.merging(scalarValues) { current, _ in current }

        return expressions.enumerated().map { index, expression in
            resolveRow(
                index: index,
                source: expression.expression,
                definitionContext: definitionContext,
                engine: engine,
                variableValues: effectiveVariableValues,
                sliderCandidateNames: sliderCandidateNames
            )
        }
    }

    static func normalizedExpressionForEvaluation(_ expression: String) -> String {
        insertImplicitMultiplication(in: normalizeImplicitVariableProducts(in: parenthesizeFractionDenominators(in: expression)))
    }

    static func scalarVariableValues(
        in expressions: [GraphEquation],
        engine: CalculatorEngine,
        variableValues: [String: Double] = [:]
    ) -> [String: Double] {
        scalarVariableValues(
            in: expressions,
            engine: engine,
            variableValues: variableValues,
            definitionContext: functionDefinitionContext(from: expressions)
        )
    }

    private static func scalarVariableValues(
        in expressions: [GraphEquation],
        engine: CalculatorEngine,
        variableValues: [String: Double],
        definitionContext: FunctionDefinitionContext
    ) -> [String: Double] {
        var values = variableValues
        var scalarValues: [String: Double] = [:]

        for _ in 0..<max(expressions.count, 1) {
            var changed = false
            for expression in expressions {
                guard let definition = ScalarDefinition(source: expression.expression),
                      scalarValues[definition.name] == nil,
                      let compiled = try? engine.compile(insertImplicitMultiplication(in: normalizeImplicitVariableProducts(in: parenthesizeFractionDenominators(in: expandFunctionCalls(in: definition.body, definitions: definitionContext.definitions))))),
                      let value = try? engine.evaluate(compiled: compiled, angleMode: .radians, variables: values) else {
                    continue
                }
                scalarValues[definition.name] = value
                values[definition.name] = value
                changed = true
            }
            if !changed { break }
        }

        return scalarValues
    }

    private static func resolveRow(
        index: Int,
        source: String,
        definitionContext: FunctionDefinitionContext,
        engine: CalculatorEngine,
        variableValues: [String: Double],
        sliderCandidateNames: Set<String>
    ) -> GraphCalculatorResolvedRow {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: nil)
        }

        let restrictedSource: RestrictedExpression
        do {
            restrictedSource = try RestrictedExpression(source: trimmed)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "Cannot read graph restriction"
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: message)
        }
        let expressionSource = restrictedSource.body

        let rawPlot: GraphCalculatorPlot
        var isFunctionDefinition = false
        if usesReservedYFunctionNotation(expressionSource) {
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: "Use y=, not y( )")
        } else if let error = definitionContext.errors[index] {
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: error)
        } else if let scalarDefinition = ScalarDefinition(source: expressionSource) {
            do {
                let expandedBody = insertImplicitMultiplication(in: normalizeImplicitVariableProducts(in: parenthesizeFractionDenominators(in: expandFunctionCalls(in: scalarDefinition.body, definitions: definitionContext.definitions))))
                let compiled = try engine.compile(expandedBody)
                if let value = try? engine.evaluate(compiled: compiled, angleMode: .radians, variables: variableValues) {
                    return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: CalculatorResultFormatter.string(for: value), errorMessage: nil)
                }
                return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: "Define missing variables")
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "Cannot define this variable"
                return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: message)
            }
        } else if let point = OrderedPairExpression(source: expressionSource) {
            rawPlot = .point(point.x, point.y)
        } else if let definition = FunctionDefinition(source: expressionSource) {
            isFunctionDefinition = true
            let expandedBody = expandFunctionCalls(in: definition.body, definitions: definitionContext.definitions)
            rawPlot = .curve(substitute(variable: definition.variable, in: expandedBody, with: "x"), restrictedSource.restrictions)
        } else if let relation = RelationExpression(source: expressionSource) {
            rawPlot = relation.plot
        } else if let equals = expressionSource.firstIndex(of: "=") {
            rawPlot = .curve(String(expressionSource[expressionSource.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines), restrictedSource.restrictions)
        } else {
            rawPlot = .curve(expressionSource, restrictedSource.restrictions)
        }

        let plot = insertImplicitMultiplication(in: normalizeImplicitVariableProducts(in: parenthesizeFractionDenominators(in: expandFunctionCalls(in: rawPlot.applying(restrictions: restrictedSource.restrictions), definitions: definitionContext.definitions))))
        if case .point = plot {
            return GraphCalculatorResolvedRow(index: index, source: source, plot: plot, displayValue: nil, errorMessage: nil)
        }
        let expanded = plot.expression
        guard !expanded.isEmpty else {
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: "Expression is empty")
        }
        let unresolved = unresolvedVariableNames(in: expanded, variableValues: variableValues)
        if !unresolved.isEmpty {
            let message = unresolved.allSatisfy { sliderCandidateNames.contains($0) }
                ? "Define \(unresolved.joined(separator: ", ")) or make slider"
                : "Define \(unresolved.joined(separator: ", "))"
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: message)
        }

        do {
            let compiled = try engine.compile(expanded)
            let hasX = containsStandaloneX(expanded) || plot.isXRelation || plot.isCurveX
            let displayValue: String?
            if hasX {
                displayValue = nil
            } else if let value = try? engine.evaluate(compiled: compiled, variables: variableValues) {
                displayValue = CalculatorResultFormatter.string(for: value)
            } else {
                displayValue = nil
            }
            if case .curve = plot, !hasX, !isFunctionDefinition {
                return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: displayValue, errorMessage: nil)
            }
            return GraphCalculatorResolvedRow(index: index, source: source, plot: plot, displayValue: displayValue, errorMessage: nil)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "Cannot graph this expression"
            return GraphCalculatorResolvedRow(index: index, source: source, plot: nil, displayValue: nil, errorMessage: message)
        }
    }

    private static func usesReservedYFunctionNotation(_ source: String) -> Bool {
        let compact = source.replacingOccurrences(of: " ", with: "")
        guard let equals = compact.firstIndex(of: "="),
              let openParen = compact.firstIndex(of: "("),
              let closeParen = compact.firstIndex(of: ")"),
              openParen < closeParen,
              closeParen < equals else {
            return false
        }
        return String(compact[..<openParen]).lowercased() == "y"
    }

    private static func functionDefinitionContext(from expressions: [GraphEquation]) -> FunctionDefinitionContext {
        let parsed = expressions.enumerated().compactMap { index, expression -> (index: Int, definition: FunctionDefinition)? in
            guard let definition = FunctionDefinition(source: expression.expression) else { return nil }
            return (index, definition)
        }
        let functionNames = Set(parsed.map(\.definition.name))
        var definitions: [String: FunctionDefinition] = [:]
        var errors: [Int: String] = [:]

        for item in parsed {
            if functionNames.contains(item.definition.variable) {
                errors[item.index] = "\(item.definition.variable)( ) is already a function"
            } else {
                definitions[item.definition.name] = item.definition
            }
        }

        return FunctionDefinitionContext(definitions: definitions, errors: errors)
    }

    private static func unresolvedVariableNames(in expression: String, variableValues: [String: Double]) -> [String] {
        let known = Set(variableValues.keys)
        var names: Set<String> = []
        for identifier in identifiers(in: expression) {
            guard identifier.count == 1,
                  !known.contains(identifier),
                  !["x", "y", "e"].contains(identifier),
                  !reservedFunctionIdentifiers.contains(identifier) else {
                continue
            }
            names.insert(identifier)
        }
        return names.sorted()
    }

    private static func identifiers(in source: String) -> [String] {
        var identifiers: [String] = []
        var current = ""

        func flushCurrent() {
            guard !current.isEmpty else { return }
            let lower = current.lowercased()
            if reservedFunctionIdentifiers.contains(lower) || lower.count == 1 {
                identifiers.append(lower)
            } else {
                identifiers.append(contentsOf: lower.map(String.init))
            }
            current = ""
        }

        for character in source {
            if character.isLetter {
                current.append(character)
            } else {
                flushCurrent()
            }
        }
        flushCurrent()
        return identifiers
    }

    private static func expandFunctionCalls(
        in plot: GraphCalculatorPlot,
        definitions: [String: FunctionDefinition]
    ) -> GraphCalculatorPlot {
        switch plot {
        case .curve(let expression, let restrictions):
            return .curve(expandFunctionCalls(in: expression, definitions: definitions), restrictions)
        case .yRelation(let expression, let relation, let restrictions):
            return .yRelation(expandFunctionCalls(in: expression, definitions: definitions), relation, restrictions)
        case .xRelation(let expression, let relation, let restrictions):
            return .xRelation(expandFunctionCalls(in: expression, definitions: definitions), relation, restrictions)
        case .curveX(let expression, let restrictions):
            return .curveX(expandFunctionCalls(in: expression, definitions: definitions), restrictions)
        case .implicitRelation(let expression, let restrictions):
            return .implicitRelation(expandFunctionCalls(in: expression, definitions: definitions), restrictions)
        case .point:
            return plot
        }
    }

    // MARK: - Implicit multiplication insertion

    /// Inserts explicit `*` operators where the CalculatorEngine would otherwise mis-parse implicit
    /// products: a digit/close-paren followed by `(` or an identifier. This prevents `^4(x+7)` from
    /// being treated as `^(4*(x+7))` and ensures `3x` and `(a)(b)` are unambiguous products.
    private static func insertImplicitMultiplication(in plot: GraphCalculatorPlot) -> GraphCalculatorPlot {
        switch plot {
        case .curve(let expression, let restrictions): return .curve(insertImplicitMultiplication(in: expression), restrictions)
        case .yRelation(let expression, let relation, let restrictions): return .yRelation(insertImplicitMultiplication(in: expression), relation, restrictions)
        case .xRelation(let expression, let relation, let restrictions): return .xRelation(insertImplicitMultiplication(in: expression), relation, restrictions)
        case .curveX(let expression, let restrictions): return .curveX(insertImplicitMultiplication(in: expression), restrictions)
        case .implicitRelation(let expression, let restrictions): return .implicitRelation(insertImplicitMultiplication(in: expression), restrictions)
        case .point: return plot
        }
    }

    private static func insertImplicitMultiplication(in expression: String) -> String {
        var result = ""
        let chars = Array(expression)
        for i in 0..<chars.count {
            result.append(chars[i])
            guard i + 1 < chars.count else { continue }
            let cur = chars[i]
            let next = chars[i + 1]
            let nextNext = i + 2 < chars.count ? chars[i + 2] : nil
            let startsImplicitProduct = next == "(" || (next.isLetter && !isScientificNotationMarker(next, after: cur, next: nextNext))
            if (cur.isNumber || cur == ")") && startsImplicitProduct {
                result.append("*")
            } else if cur == ")" && next.isNumber {
                // (x+1)2 → (x+1)*2
                result.append("*")
            } else if cur.isLetter && (i == 0 || !chars[i - 1].isLetter) && next == "(" {
                // Standalone single-letter variable before paren: x(x+1) → x*(x+1), a(x+1) → a*(x+1).
                // Safe because normalizeImplicitVariableProducts has already run, so multi-char
                // function names like sin/cos remain as one token and their last letter is NOT
                // standalone (it is preceded by another letter).
                result.append("*")
            }
        }
        return result
    }

    private static func isScientificNotationMarker(_ character: Character, after previous: Character, next: Character?) -> Bool {
        guard previous.isNumber,
              character == "e" || character == "E" else {
            return false
        }
        guard let next else { return false }
        return next.isNumber || next == "+" || next == "-"
    }

    private static func normalizeImplicitVariableProducts(in plot: GraphCalculatorPlot) -> GraphCalculatorPlot {
        switch plot {
        case .curve(let expression, let restrictions):
            return .curve(normalizeImplicitVariableProducts(in: expression), restrictions)
        case .yRelation(let expression, let relation, let restrictions):
            return .yRelation(normalizeImplicitVariableProducts(in: expression), relation, restrictions)
        case .xRelation(let expression, let relation, let restrictions):
            return .xRelation(normalizeImplicitVariableProducts(in: expression), relation, restrictions)
        case .curveX(let expression, let restrictions):
            return .curveX(normalizeImplicitVariableProducts(in: expression), restrictions)
        case .implicitRelation(let expression, let restrictions):
            return .implicitRelation(normalizeImplicitVariableProducts(in: expression), restrictions)
        case .point:
            return plot
        }
    }

    private static func normalizeImplicitVariableProducts(in expression: String) -> String {
        var output = ""
        var currentIdentifier = ""

        func flushIdentifier() {
            guard !currentIdentifier.isEmpty else { return }
            output += normalizedIdentifier(currentIdentifier)
            currentIdentifier = ""
        }

        for character in expression {
            if character.isLetter {
                currentIdentifier.append(character)
            } else {
                flushIdentifier()
                output.append(character)
            }
        }
        flushIdentifier()

        return output
    }

    private static func normalizedIdentifier(_ identifier: String) -> String {
        let lower = identifier.lowercased()
        let reserved: Set<String> = [
            "pi", "theta",
            "sin", "cos", "tan", "asin", "acos", "atan",
            "sqrt", "abs", "log", "ln", "min", "max"
        ]
        guard identifier.count > 1, !reserved.contains(lower) else { return identifier }
        return identifier.map(String.init).joined(separator: "*")
    }

    private static func expandFunctionCalls(
        in expression: String,
        definitions: [String: FunctionDefinition],
        depth: Int = 0
    ) -> String {
        guard depth < 6, !definitions.isEmpty else { return expression }

        var output = ""
        var index = expression.startIndex

        while index < expression.endIndex {
            let character = expression[index]
            if character.isLetter,
               let openParen = expression.index(index, offsetBy: 1, limitedBy: expression.endIndex),
               openParen < expression.endIndex,
               expression[openParen] == "(",
               let definition = definitions[String(character)],
               let closeParen = matchingCloseParen(in: expression, openIndex: openParen) {
                let rawArgument = String(expression[expression.index(after: openParen)..<closeParen])
                let expandedArgument = expandFunctionCalls(in: rawArgument, definitions: definitions, depth: depth + 1)
                let substituted = substitute(variable: definition.variable, in: definition.body, with: expandedArgument)
                output += "(\(expandFunctionCalls(in: substituted, definitions: definitions, depth: depth + 1)))"
                index = expression.index(after: closeParen)
            } else {
                output.append(character)
                index = expression.index(after: index)
            }
        }

        return output
    }

    private static func matchingCloseParen(in expression: String, openIndex: String.Index) -> String.Index? {
        var depth = 0
        var index = openIndex
        while index < expression.endIndex {
            if expression[index] == "(" {
                depth += 1
            } else if expression[index] == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = expression.index(after: index)
        }
        return nil
    }

    private static func substitute(variable: String, in body: String, with argument: String) -> String {
        var output = ""
        var index = body.startIndex

        while index < body.endIndex {
            let character = body[index]
            if String(character) == variable,
               !isInsideReservedIdentifier(at: index, in: body) {
                if needsImplicitProduct(before: index, in: body) {
                    output += "*"
                }
                output += "(\(argument))"
                if needsImplicitProduct(after: index, in: body) {
                    output += "*"
                }
            } else {
                output.append(character)
            }
            index = body.index(after: index)
        }

        return output
    }

    private static func isInsideReservedIdentifier(at index: String.Index, in text: String) -> Bool {
        guard text[index].isLetter else { return false }
        var start = index
        var end = text.index(after: index)

        while start > text.startIndex {
            let previous = text.index(before: start)
            guard text[previous].isLetter else { break }
            start = previous
        }

        while end < text.endIndex, text[end].isLetter {
            end = text.index(after: end)
        }

        let identifier = String(text[start..<end]).lowercased()
        return identifier.count > 1 && reservedFunctionIdentifiers.contains(identifier)
    }

    private static func needsImplicitProduct(before index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return false }
        let previous = text[text.index(before: index)]
        return previous.isLetter || previous.isNumber || previous == ")"
    }

    private static func needsImplicitProduct(after index: String.Index, in text: String) -> Bool {
        let next = text.index(after: index)
        guard next < text.endIndex else { return false }
        let character = text[next]
        return character.isLetter || character.isNumber || character == "("
    }

    private static func containsStandaloneX(_ expression: String) -> Bool {
        var index = expression.startIndex
        while index < expression.endIndex {
            if expression[index] == "x",
               isIdentifierBoundary(before: index, in: expression),
               isIdentifierBoundary(after: index, in: expression) {
                return true
            }
            index = expression.index(after: index)
        }
        return false
    }

    private static func isIdentifierBoundary(before index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return true }
        let previous = text[text.index(before: index)]
        return !previous.isLetter && !previous.isNumber
    }

    private static func isIdentifierBoundary(after index: String.Index, in text: String) -> Bool {
        let next = text.index(after: index)
        guard next < text.endIndex else { return true }
        let character = text[next]
        return !character.isLetter && !character.isNumber
    }

    private static let reservedFunctionIdentifiers: Set<String> = [
        "pi", "theta",
        "sin", "cos", "tan", "asin", "acos", "atan",
        "sec", "csc", "cot",
        "sqrt", "cbrt", "root",
        "abs", "sign",
        "log", "ln",
        "floor", "ceil", "ceiling", "round",
        "min", "max",
        "mod", "remainder", "gcd", "lcm"
    ]

    private struct RestrictedExpression {
        let body: String
        let restrictions: GraphCalculatorPlotRestrictions

        init(source: String) throws {
            var remaining = source.trimmingCharacters(in: .whitespacesAndNewlines)
            var conditions: [GraphCalculatorPlotRestrictionCondition] = []

            while remaining.last == "}" {
                guard let openBrace = remaining.lastIndex(of: "{") else {
                    throw RestrictionParseError.invalidRestriction
                }
                let clause = String(remaining[remaining.index(after: openBrace)..<remaining.index(before: remaining.endIndex)])
                conditions.insert(contentsOf: try Self.conditions(in: clause), at: 0)
                remaining = String(remaining[..<openBrace]).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if remaining.contains("{") || remaining.contains("}") {
                throw RestrictionParseError.invalidRestriction
            }

            body = remaining
            restrictions = GraphCalculatorPlotRestrictions(conditions: conditions)
        }

        private static func conditions(in clause: String) throws -> [GraphCalculatorPlotRestrictionCondition] {
            let normalized = clause
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "−", with: "-")
                .replacingOccurrences(of: "≤", with: "<=")
                .replacingOccurrences(of: "≥", with: ">=")
            guard !normalized.isEmpty else {
                throw RestrictionParseError.invalidRestriction
            }

            var operands: [String] = []
            var relations: [GraphCalculatorPlotRestrictionCondition.Relation] = []
            var current = ""
            var index = normalized.startIndex
            while index < normalized.endIndex {
                if normalized[index] == "<" || normalized[index] == ">" {
                    operands.append(current)
                    current = ""
                    let relationStart = index
                    let next = normalized.index(after: index)
                    let includesEqual = next < normalized.endIndex && normalized[next] == "="
                    if normalized[relationStart] == "<" {
                        relations.append(includesEqual ? .lessThanOrEqual : .lessThan)
                    } else {
                        relations.append(includesEqual ? .greaterThanOrEqual : .greaterThan)
                    }
                    index = includesEqual ? normalized.index(after: next) : next
                } else {
                    current.append(normalized[index])
                    index = normalized.index(after: index)
                }
            }
            operands.append(current)

            guard relations.count >= 1, operands.count == relations.count + 1 else {
                throw RestrictionParseError.invalidRestriction
            }

            return try relations.indices.map { relationIndex in
                try condition(left: operands[relationIndex], relation: relations[relationIndex], right: operands[relationIndex + 1])
            }
        }

        private static func condition(
            left: String,
            relation: GraphCalculatorPlotRestrictionCondition.Relation,
            right: String
        ) throws -> GraphCalculatorPlotRestrictionCondition {
            if let variable = variable(left), let value = number(right) {
                return GraphCalculatorPlotRestrictionCondition(variable: variable, relation: relation, value: value)
            }
            if let value = number(left), let variable = variable(right) {
                return GraphCalculatorPlotRestrictionCondition(variable: variable, relation: relation.inverted, value: value)
            }
            throw RestrictionParseError.invalidRestriction
        }

        private static func variable(_ value: String) -> GraphCalculatorPlotRestrictionCondition.Variable? {
            GraphCalculatorPlotRestrictionCondition.Variable(rawValue: value.lowercased())
        }

        private static func number(_ value: String) -> Double? {
            guard let number = Double(value), number.isFinite else { return nil }
            return number
        }
    }

    private enum RestrictionParseError: LocalizedError {
        case invalidRestriction

        var errorDescription: String? {
            "Use restrictions like {0<x<6}, {x>0}, or {y≤10}"
        }
    }

    private struct RelationExpression {
        let plot: GraphCalculatorPlot

        init?(source: String) {
            let compact = source.replacingOccurrences(of: " ", with: "")
            guard let match = Self.firstRelation(in: compact) else { return nil }

            let left = String(compact[..<match.range.lowerBound])
            let right = String(compact[match.range.upperBound...])
            guard !left.isEmpty, !right.isEmpty else { return nil }

            if left == "y" {
                plot = .yRelation(right, match.relation, .unrestricted)
            } else if right == "y" {
                plot = .yRelation(left, match.relation.inverted, .unrestricted)
            } else if left == "x" {
                if match.relation == .equal && Self.containsY(right) {
                    plot = .curveX(right, .unrestricted)
                } else {
                    plot = .xRelation(right, GraphCalculatorXRelation(match.relation), .unrestricted)
                }
            } else if right == "x" {
                if match.relation == .equal && Self.containsY(left) {
                    plot = .curveX(left, .unrestricted)
                } else {
                    plot = .xRelation(left, GraphCalculatorXRelation(match.relation.inverted), .unrestricted)
                }
            } else if match.relation == .equal,
                      Self.isXYOnlyRelation(left: left, right: right) {
                plot = .implicitRelation("(\(left))-(\(right))", .unrestricted)
            } else {
                return nil
            }
        }

        private static func containsY(_ expression: String) -> Bool {
            GraphCalculatorExpressionResolver.identifiers(in: expression).contains("y")
        }

        private static func isXYOnlyRelation(left: String, right: String) -> Bool {
            let names = Set(GraphCalculatorExpressionResolver.identifiers(in: "\(left) \(right)"))
            return !names.isEmpty
                && names.isSubset(of: ["x", "y", "e", "pi"])
                && (names.contains("x") || names.contains("y"))
        }

        private static func firstRelation(in source: String) -> (range: Range<String.Index>, relation: GraphCalculatorYRelation)? {
            let operators: [(String, GraphCalculatorYRelation)] = [
                ("<=", .lessThanOrEqual),
                ("≥", .greaterThanOrEqual),
                ("≤", .lessThanOrEqual),
                (">=", .greaterThanOrEqual),
                ("<", .lessThan),
                (">", .greaterThan),
                ("=", .equal)
            ]

            return operators
                .compactMap { symbol, relation in
                    source.range(of: symbol).map { (range: $0, relation: relation) }
                }
                .min { $0.range.lowerBound < $1.range.lowerBound }
        }
    }

    private struct FunctionDefinition: Equatable {
        let name: String
        let variable: String
        let body: String

        init?(source: String) {
            let trimmed = source.replacingOccurrences(of: " ", with: "")
            guard trimmed.count >= 6,
                  let equals = trimmed.firstIndex(of: "="),
                  let openParen = trimmed.firstIndex(of: "("),
                  let closeParen = trimmed.firstIndex(of: ")"),
                  openParen < closeParen,
                  closeParen < equals else {
                return nil
            }

            let name = String(trimmed[..<openParen])
            let variable = String(trimmed[trimmed.index(after: openParen)..<closeParen])
            let body = String(trimmed[trimmed.index(after: equals)...])

            guard name.count == 1,
                  name.first?.isLetter == true,
                  name.lowercased() != "y",
                  variable.count == 1,
                  variable.first?.isLetter == true,
                  !body.isEmpty else {
                return nil
            }

            self.name = name
            self.variable = variable
            self.body = body
        }
    }

    private struct ScalarDefinition: Equatable {
        let name: String
        let body: String

        init?(source: String) {
            let trimmed = source.replacingOccurrences(of: " ", with: "")
            guard !trimmed.contains("("),
                  let equals = trimmed.firstIndex(of: "=") else {
                return nil
            }

            let name = String(trimmed[..<equals]).lowercased()
            let body = String(trimmed[trimmed.index(after: equals)...])
            guard name.count == 1,
                  name.first?.isLetter == true,
                  !["x", "y"].contains(name),
                  !body.isEmpty else {
                return nil
            }

            self.name = name
            self.body = body
        }
    }

    private struct OrderedPairExpression: Equatable {
        let x: Double
        let y: Double

        init?(source: String) {
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.first == "(",
                  trimmed.last == ")" else {
                return nil
            }

            let contents = trimmed.dropFirst().dropLast()
            let pieces = contents.split(separator: ",", omittingEmptySubsequences: false)
            guard pieces.count == 2,
                  let x = Double(pieces[0].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "−", with: "-")),
                  let y = Double(pieces[1].trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "−", with: "-")),
                  x.isFinite,
                  y.isFinite else {
                return nil
            }

            self.x = x
            self.y = y
        }
    }

    // MARK: - Fraction denominator parenthesization

    /// Wraps unparenthesized fraction denominators in () before normalization runs, so that
    /// `normalizeImplicitVariableProducts` does not break implicit products inside denominators.
    /// Example: `1/2x*x` → `1/(2x)*x` → after normalization → `1/(2*x)*x = 1/2` (line),
    /// not `(1/2)*x*x = x²/2` (parabola).
    private static func parenthesizeFractionDenominators(in plot: GraphCalculatorPlot) -> GraphCalculatorPlot {
        switch plot {
        case .curve(let expr, let restrictions): return .curve(parenthesizeFractionDenominators(in: expr), restrictions)
        case .yRelation(let expr, let rel, let restrictions): return .yRelation(parenthesizeFractionDenominators(in: expr), rel, restrictions)
        case .xRelation(let expr, let rel, let restrictions): return .xRelation(parenthesizeFractionDenominators(in: expr), rel, restrictions)
        case .curveX(let expr, let restrictions): return .curveX(parenthesizeFractionDenominators(in: expr), restrictions)
        case .implicitRelation(let expr, let restrictions): return .implicitRelation(parenthesizeFractionDenominators(in: expr), restrictions)
        case .point: return plot
        }
    }

    private static func parenthesizeFractionDenominators(in expression: String) -> String {
        var characters = Array(expression)
        var offset = 0
        while offset < characters.count {
            guard characters[offset] == "/" else { offset += 1; continue }
            let denomStart = offset + 1
            guard denomStart < characters.count else { break }
            var depth = 0
            var denomEnd = denomStart
            while denomEnd < characters.count {
                let c = characters[denomEnd]
                if c == "(" { depth += 1 }
                else if c == ")" {
                    if depth == 0 { break }
                    depth -= 1
                } else if depth == 0 && isDenomBoundary(c) {
                    break
                }
                denomEnd += 1
            }
            guard denomEnd > denomStart else { offset += 1; continue }
            // Check if denominator is already fully wrapped in a *single* matching () pair.
            // Checking only start/end chars is insufficient: "(a)(b)" starts with ( and ends with )
            // but those parens don't match — the opening ( closes at index 2, not at the end.
            let alreadyWrapped: Bool
            if characters[denomStart] == "(" {
                var checkDepth = 0
                var matchingClose = denomStart
                for i in denomStart..<denomEnd {
                    if characters[i] == "(" { checkDepth += 1 }
                    else if characters[i] == ")" {
                        checkDepth -= 1
                        if checkDepth == 0 { matchingClose = i; break }
                    }
                }
                alreadyWrapped = (matchingClose == denomEnd - 1)
            } else {
                alreadyWrapped = false
            }
            if !alreadyWrapped {
                characters.insert(")", at: denomEnd)
                characters.insert("(", at: denomStart)
                offset = denomEnd + 2
            } else {
                offset = denomEnd
            }
        }
        return String(characters)
    }

    private static func isDenomBoundary(_ c: Character) -> Bool {
        c == "+" || c == "-" || c == "*" || c == "/" || c == "=" || c == "," || c == "<" || c == ">"
    }
}

private extension GraphCalculatorPlot {
    var expression: String {
        switch self {
        case .curve(let expression, _), .yRelation(let expression, _, _), .xRelation(let expression, _, _), .curveX(let expression, _), .implicitRelation(let expression, _):
            return expression
        case .point(let x, let y):
            return "(\(x),\(y))"
        }
    }

    var isXRelation: Bool {
        if case .xRelation = self { return true }
        return false
    }

    var isCurveX: Bool {
        if case .curveX = self { return true }
        return false
    }

    func applying(restrictions: GraphCalculatorPlotRestrictions) -> GraphCalculatorPlot {
        guard !restrictions.isEmpty else { return self }
        switch self {
        case .curve(let expression, _):
            return .curve(expression, restrictions)
        case .yRelation(let expression, let relation, _):
            return .yRelation(expression, relation, restrictions)
        case .xRelation(let expression, let relation, _):
            return .xRelation(expression, relation, restrictions)
        case .curveX(let expression, _):
            return .curveX(expression, restrictions)
        case .implicitRelation(let expression, _):
            return .implicitRelation(expression, restrictions)
        case .point:
            return self
        }
    }
}

private extension GraphCalculatorYRelation {
    var inverted: GraphCalculatorYRelation {
        switch self {
        case .equal: return .equal
        case .lessThan: return .greaterThan
        case .lessThanOrEqual: return .greaterThanOrEqual
        case .greaterThan: return .lessThan
        case .greaterThanOrEqual: return .lessThanOrEqual
        }
    }
}

private extension GraphCalculatorXRelation {
    init(_ relation: GraphCalculatorYRelation) {
        switch relation {
        case .equal: self = .equal
        case .lessThan: self = .lessThan
        case .lessThanOrEqual: self = .lessThanOrEqual
        case .greaterThan: self = .greaterThan
        case .greaterThanOrEqual: self = .greaterThanOrEqual
        }
    }
}

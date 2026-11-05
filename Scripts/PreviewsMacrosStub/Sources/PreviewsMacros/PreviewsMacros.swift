import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxMacros

/// Matches the type name SwiftUI's `#Preview` declaration points at
/// (`#externalMacro(module: "PreviewsMacros", type: "SwiftUIView")`).
/// Previews only matter inside Xcode, so the stub emits no declarations.
public struct SwiftUIView: DeclarationMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in context: some MacroExpansionContext) throws -> [DeclSyntax]
    {
        []
    }
}

@main
struct PreviewsMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [
        SwiftUIView.self,
    ]
}

import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/diagnostic/diagnostic.dart' as analyzer;
import 'package:analyzer/source/line_info.dart';
import 'package:package_config/package_config.dart';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:scip_dart/src/kind_generator.dart';
import 'package:scip_dart/src/metadata.dart';
import 'package:scip_dart/src/gen/scip.pb.dart';
import 'package:scip_dart/src/relationship_generator.dart';
import 'package:scip_dart/src/symbol_generator.dart';
import 'package:scip_dart/src/utils.dart';

List<SymbolInformation> globalExternalSymbols = [];

class ScipVisitor extends GeneralizingAstVisitor {
  final String _relativePath;
  final String _projectRoot;
  final LineInfo _lineInfo;
  final List<analyzer.Diagnostic> _analysisErrors;

  final SymbolGenerator _symbolGenerator;

  final List<Occurrence> occurrences = [];
  final List<SymbolInformation> symbols = [];

  ScipVisitor(
    this._relativePath,
    this._projectRoot,
    this._lineInfo,
    this._analysisErrors,
    PackageConfig packageConfig,
    Pubspec pubspec,
  ) : _symbolGenerator = SymbolGenerator(packageConfig, pubspec) {
    final fileSymbol = _symbolGenerator.fileSymbolFor(_relativePath);
    occurrences.add(
      Occurrence(
        symbol: fileSymbol,
        range: [0, 0, 0],
        syntaxKind: SyntaxKind.IdentifierModule,
        symbolRoles: SymbolRole.Definition.value,
      ),
    );
    symbols.add(SymbolInformation(symbol: fileSymbol));
  }

  @override
  void visitNode(AstNode node) {
    // [visitDeclaration] on the [GeneralizingAstVisitor] does not match parameters
    // even though the parameter node extends [Declaration]. This is a workaround
    // to correctly parse all [Declaration] ast nodes.
    if (node is Declaration) {
      _visitDeclaration(node);
    } else if (node is FormalParameter) {
      _visitFormalParameter(node);
    } else if (node is SimpleIdentifier) {
      _visitSimpleIdentifier(node);
    } else if (node is NamedType) {
      _visitNamedType(node);
    } else if (node is ImportPrefixReference) {
      _visitImportPrefixReference(node);
    } else if (node is NamedArgument) {
      _visitNamedArgument(node);
    } else if (node is DeclaredVariablePattern) {
      _visitDeclaredVariablePattern(node);
    } else if (node is AssignedVariablePattern) {
      _visitAssignedVariablePattern(node);
    } else if (node is PatternField) {
      _visitPatternField(node);
    } else if (node is UriBasedDirective) {
      _visitUriBasedDirective(node);
    } else if (node is PartOfDirective) {
      _visitPartOfDirective(node);
    }

    super.visitNode(node);
  }

  void _visitDeclaration(Declaration node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    final relationships = relationshipsFor(node, element, _symbolGenerator);

    _registerAsDefinition(element, node, relationships: relationships);
  }

  void _visitFormalParameter(FormalParameter node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    // if the parameter is a `this.someFieldOnTheClass`, we need to register
    // it as a reference to said field, as well as a declaration of a parameter.
    if (node is FieldFormalParameter) {
      final fieldElement = (element as FieldFormalParameterElement).field;
      if (fieldElement == null) return;
      _registerAsReference(
        fieldElement,
        node,
        offset: node.name.offset,
        length: node.name.length,
      );

      // non-named parameters are considered 'local' symbols, and when combined
      // with field formal parameters (this.foo), do not contain a declaration.
      // if its not named, do not register it as a definition as well.
      if (!node.isNamed) return;
    }

    _registerAsDefinition(element, node);
  }

  void _visitSimpleIdentifier(SimpleIdentifier node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    if (node.inDeclarationContext()) {
      _registerAsDefinition(element, node);
    } else {
      _registerAsReference(
        element,
        node,
        offset: node.offset,
        length: node.name.length,
      );
    }
  }

  void _visitNamedType(NamedType node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    _registerAsReference(
      element,
      node,
      offset: node.name.offset,
      length: node.name.length,
    );
  }

  void _visitImportPrefixReference(ImportPrefixReference node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    _registerAsReference(
      element,
      node,
      offset: node.name.offset,
      length: node.name.length,
    );
  }

  void _visitNamedArgument(NamedArgument node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    _registerAsReference(
      element,
      node,
      offset: node.name.offset,
      length: node.name.length,
    );
  }

  void _visitDeclaredVariablePattern(DeclaredVariablePattern node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    _registerAsDefinition(element, node);
  }

  void _visitAssignedVariablePattern(AssignedVariablePattern node) {
    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    _registerAsReference(
      element,
      node,
      offset: node.name.offset,
      length: node.name.length,
    );
  }

  void _visitPatternField(PatternField node) {
    // `:foo` shorthand fields have no explicit name token, the getter
    // reference shares the name of the variable pattern
    final pattern = node.pattern.unParenthesized;
    final nameToken =
        node.name?.name ?? (pattern is VariablePattern ? pattern.name : null);
    if (nameToken == null) return;

    final element = _symbolGenerator.elementFor(node);
    if (element == null) return;

    _registerAsReference(
      element,
      node,
      offset: nameToken.offset,
      length: nameToken.length,
    );
  }

  void _visitUriBasedDirective(UriBasedDirective node) {
    final fragment = switch (node) {
      ImportDirective() => node.libraryImport?.importedLibrary?.firstFragment,
      ExportDirective() => node.libraryExport?.exportedLibrary?.firstFragment,
      PartDirective() => node.partInclude?.includedFragment,
    };
    if (fragment == null) return;

    _registerAsFileReference(fragment, node.uri);
  }

  void _visitPartOfDirective(PartOfDirective node) {
    // `part of some.library;` (without a uri) only names the library, there
    // is no file path to reference
    final uri = node.uri;
    if (uri == null) return;

    final unit = node.thisOrAncestorOfType<CompilationUnit>();
    final fragment = unit?.declaredFragment?.enclosingFragment;
    if (fragment == null) return;

    _registerAsFileReference(fragment, uri);
  }

  /// Registers the [uri] string of a directive as a reference to the file
  /// symbol of [fragment]
  ///
  /// If [fragment] exists outside of the projects source, it will be added to
  /// the [globalExternalSymbols].
  void _registerAsFileReference(LibraryFragment fragment, StringLiteral uri) {
    final symbol = _symbolGenerator.fileSymbolForFragment(fragment);

    occurrences.add(
      Occurrence(
        range: _lineInfo.getRange(uri.offset, uri.length),
        symbol: symbol,
      ),
    );

    if (!fragment.source.fullName.startsWith(_projectRoot) &&
        !globalExternalSymbols.any(
          (symbolInfo) => symbolInfo.symbol == symbol,
        )) {
      globalExternalSymbols.add(
        SymbolInformation(symbol: symbol, kind: SymbolInformation_Kind.File),
      );
    }
  }

  /// Registers the provided [element] as a reference to an existing definition
  ///
  /// [node] refers to the ast node where the reference exists, [element]
  /// is the resolved element of the downstream element.
  ///
  /// If [element] exists outside of the projects source, it will be added to the
  /// [globalExternalSymbols].
  void _registerAsReference(
    Element element,
    AstNode node, {
    required int offset,
    required int length,
  }) {
    final symbol = _symbolGenerator.symbolFor(element);
    if (symbol != null) {
      final meta = getSymbolMetadata(element, offset, _analysisErrors);
      occurrences.add(
        Occurrence(
          range: _lineInfo.getRange(offset, length),
          symbol: symbol,
          diagnostics: meta.diagnostics,
        ),
      );

      if (!element.source!.fullName.startsWith(_projectRoot)) {
        if (!globalExternalSymbols.any(
          (symbolInfo) => symbolInfo.symbol == symbol,
        )) {
          final meta = getSymbolMetadata(element, offset, _analysisErrors);
          globalExternalSymbols.add(
            SymbolInformation(
              symbol: symbol,
              documentation: meta.documentation,
              signatureDocumentation: meta.signatureDocumentation,
              kind: symbolKindFor(element),
            ),
          );
        }
      }
    }
  }

  /// Registers a provided [element] as a definition
  ///
  /// This adds both a symbol, and an occurrence for the element and it's
  /// name
  void _registerAsDefinition(
    Element element,
    AstNode node, {
    List<Relationship>? relationships,
  }) {
    final symbol = _symbolGenerator.symbolFor(element);
    if (symbol == null) return;

    final meta = getSymbolMetadata(
      element,
      element.nameOffset,
      _analysisErrors,
    );
    // variables joined together within a logical-or pattern, or a shared
    // case scope, share a single symbol. Only register its information once
    final isJoinedVariable =
        element is PatternVariableElement && element.join != null;
    if (!isJoinedVariable || !symbols.any((s) => s.symbol == symbol)) {
      symbols.add(
        SymbolInformation(
          symbol: symbol,
          documentation: meta.documentation,
          relationships: relationships,
          signatureDocumentation: meta.signatureDocumentation,
          kind: symbolKindFor(element),
        ),
      );
    }

    occurrences.add(
      Occurrence(
        range: _lineInfo.getRange(element.nameOffset, element.nameLength),
        symbol: symbol,
        symbolRoles: SymbolRole.Definition.value,
        diagnostics: meta.diagnostics,
        enclosingRange: _lineInfo.getRange(node.offset, node.length),
      ),
    );
  }
}

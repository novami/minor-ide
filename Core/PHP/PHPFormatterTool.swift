import Foundation

/// What adding a formatter to a project takes: its Composer package and a configuration file.
nonisolated public extension PHPFormatter.Tool {
	var package: String { self == .dressCode ? "dresscode/dresscode" : "friendsofphp/php-cs-fixer" }

	/// The configuration file to create.
	var configurationFile: String { self == .dressCode ? "dresscode.neon" : ".php-cs-fixer.dist.php" }

	/// A configuration for PSR-12, or the Nette standard where the tool knows it, covering the
	/// folders `root` has for its own code.
	func configuration(for root: URL, isNette: Bool, usesTabs: Bool) -> String {
		var isFolder: ObjCBool = false
		let folders = ["app", "src", "lib", "tests"].filter {
			FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path, isDirectory: &isFolder) && isFolder.boolValue
		}
		switch self {
		case .dressCode:
			let paths = (folders.isEmpty ? ["."] : folders).map { "\t- " + $0 + "\n" }.joined()
			return "use:\n\t- " + (isNette ? "nette" : "psr12") + "\n\npaths:\n" + paths + "\nexcludePaths:\n\t- vendor\n\t- temp\n"
		case .csFixer:
			let paths = folders.isEmpty ? "__DIR__" : "[" + folders.map { "__DIR__ . '/" + $0 + "'" }.joined(separator: ", ") + "]"
			return """
			<?php

			$finder = PhpCsFixer\\Finder::create()
			    ->in(\(paths))
			    ->exclude(['vendor', 'temp', 'var']);

			return (new PhpCsFixer\\Config())
			    ->setRules(['@PSR12' => true])
			    ->setIndent(\(usesTabs ? #""\t""# : "'    '"))
			    ->setFinder($finder);

			"""
		}
	}

	/// Creates the configuration file, never over an existing one. Returns its place.
	@discardableResult
	func createConfiguration(in root: URL, isNette: Bool, usesTabs: Bool) throws -> URL {
		let file = root.appendingPathComponent(configurationFile)
		try Data(configuration(for: root, isNette: isNette, usesTabs: usesTabs).utf8).write(to: file, options: .withoutOverwriting)
		return file
	}
}

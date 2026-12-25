/// PHP run by the selected interpreter (`-r`): it prints the declarations of everything built in
/// as PHP source. Must work on PHP 7.2 and newer and define nothing global itself.
nonisolated enum PHPStubScript {
	/// Changes when the version or the loaded extensions do.
	static let fingerprint = #"""
	echo PHP_VERSION;
	foreach (get_loaded_extensions() as $e) echo '|', $e, ':', phpversion($e);
	"""#

	static let endMarker = "// end of stubs"

	static let declarations = #"""
	call_user_func(function () {
		$out = array();
		$add = function ($name, $code) use (&$out) {
			$cut = strrpos($name, '\\');
			$out[$cut === false ? '' : substr($name, 0, $cut)][] = $code;
		};
		$short = function ($name) {
			$cut = strrpos($name, '\\');
			return $cut === false ? $name : substr($name, $cut + 1);
		};
		$value = function ($v) {
			if (is_resource($v) || is_object($v) && !(PHP_VERSION_ID >= 80100 && $v instanceof \UnitEnum)) return 'null';
			return var_export($v, true);
		};
		$type = function ($t) use (&$type) {
			if ($t instanceof \ReflectionNamedType) {
				$n = $t->getName();
				if (!$t->isBuiltin() && !in_array($n, array('self', 'static', 'parent'))) $n = '\\' . $n;
				return ($t->allowsNull() && $n !== 'mixed' && $n !== 'null' ? '?' : '') . $n;
			}
			$union = class_exists('ReflectionUnionType', false) && $t instanceof \ReflectionUnionType;
			$parts = array();
			foreach ($t->getTypes() as $p) {
				$s = $type($p);
				$parts[] = $union && !($p instanceof \ReflectionNamedType) ? "($s)" : $s;
			}
			return implode($union ? '|' : '&', $parts);
		};
		$function = function ($f, $name) use ($type, $value) {
			$params = array();
			foreach ($f->getParameters() as $p) {
				$s = $p->hasType() ? $type($p->getType()) . ' ' : '';
				$s .= ($p->isPassedByReference() ? '&' : '') . ($p->isVariadic() ? '...' : '') . '$' . $p->getName();
				if ($p->isOptional() && !$p->isVariadic()) {
					$default = 'null';
					try {
						if ($p->isDefaultValueAvailable()) {
							if ($p->isDefaultValueConstant()) {
								$default = $p->getDefaultValueConstantName();
								if (!preg_match('/^(\\\\|self::|static::|parent::)/i', $default)) $default = '\\' . $default;
							} else {
								$default = $value($p->getDefaultValue());
							}
						}
					} catch (\Throwable $e) {
					}
					$s .= ' = ' . $default;
				}
				$params[] = $s;
			}
			$return = $f->getReturnType();
			if (!$return && method_exists($f, 'getTentativeReturnType')) $return = $f->getTentativeReturnType();
			return 'function ' . ($f->returnsReference() ? '&' : '') . $name . '(' . implode(', ', $params) . ')' . ($return ? ': ' . $type($return) : '');
		};
		$visibility = function ($m) {
			return $m->isPrivate() ? 'private' : ($m->isProtected() ? 'protected' : 'public');
		};

		foreach (get_defined_constants(true) as $group => $constants) {
			if ($group === 'user') continue;
			foreach ($constants as $name => $v) {
				if (!preg_match('/^[A-Za-z_\x80-\xff\\\\][A-Za-z0-9_\x80-\xff\\\\]*$/', $name) || in_array(strtolower($name), array('true', 'false', 'null'))) continue;
				$add($name, 'const ' . $short($name) . ' = ' . $value($v) . ';');
			}
		}
		$functions = get_defined_functions();
		foreach ($functions['internal'] as $name) {
			if (!function_exists($name)) continue;
			$f = new \ReflectionFunction($name);
			$add($f->getName(), ($f->isDeprecated() ? "#[\\Deprecated]\n" : '') . $function($f, $short($f->getName())) . ' {}');
		}
		$done = array();
		foreach (array_merge(get_declared_interfaces(), get_declared_traits(), get_declared_classes()) as $declared) {
			$c = new \ReflectionClass($declared);
			$name = $c->getName();
			if (!$c->isInternal() || isset($done[$name])) continue;
			$done[$name] = true;
			$enum = method_exists($c, 'isEnum') && $c->isEnum();
			$kind = $c->isInterface() ? 'interface' : ($c->isTrait() ? 'trait' : ($enum ? 'enum' : 'class'));
			$head = '';
			if ($kind === 'class') {
				if ($c->isFinal()) $head .= 'final ';
				if ($c->isAbstract()) $head .= 'abstract ';
				if (method_exists($c, 'isReadOnly') && $c->isReadOnly()) $head .= 'readonly ';
			}
			$head .= $kind . ' ' . $short($name);
			$parent = $c->getParentClass();
			if ($parent) $head .= ' extends \\' . $parent->getName();
			// Only the interfaces not inherited from the parent or another interface.
			$interfaces = $c->getInterfaceNames();
			$inherited = $parent ? $parent->getInterfaceNames() : array();
			foreach ($interfaces as $i) {
				$r = new \ReflectionClass($i);
				$inherited = array_merge($inherited, $r->getInterfaceNames());
			}
			if ($enum) $inherited = array_merge($inherited, array('UnitEnum', 'BackedEnum'));
			$own = array_diff($interfaces, $inherited);
			if ($own) $head .= ($kind === 'interface' ? ' extends \\' : ' implements \\') . implode(', \\', $own);
			$body = array();
			foreach ($c->getReflectionConstants() as $k) {
				if ($k->getDeclaringClass()->getName() !== $name) continue;
				try {
					if ($enum && $k->isEnumCase()) {
						$body[] = 'case ' . $k->getName() . ';';
						continue;
					}
					$v = $value($k->getValue());
				} catch (\Throwable $e) {
					$v = 'null';
				}
				$body[] = $visibility($k) . ' const ' . $k->getName() . ' = ' . $v . ';';
			}
			foreach ($c->getProperties() as $p) {
				if ($p->getDeclaringClass()->getName() !== $name || $p->isPrivate()) continue;
				$s = $visibility($p) . ($p->isStatic() ? ' static' : '');
				if (method_exists($p, 'isReadOnly') && $p->isReadOnly()) $s .= ' readonly';
				if (method_exists($p, 'getType') && $p->getType()) $s .= ' ' . $type($p->getType());
				$body[] = $s . ' $' . $p->getName() . ';';
			}
			foreach ($c->getMethods() as $m) {
				if ($m->getDeclaringClass()->getName() !== $name || $m->isPrivate()) continue;
				$abstract = $kind === 'interface' || $m->isAbstract();
				$s = ($m->isAbstract() && $kind !== 'interface' ? 'abstract ' : '') . ($m->isFinal() ? 'final ' : '')
					. $visibility($m) . ($m->isStatic() ? ' static ' : ' ');
				$body[] = ($m->isDeprecated() ? '#[\\Deprecated] ' : '') . $s . $function($m, $m->getName()) . ($abstract ? ';' : ' {}');
			}
			$add($name, $head . " {\n\t" . implode("\n\t", $body) . "\n}");
		}
		echo "<?php\n";
		foreach ($out as $namespace => $code) {
			echo 'namespace ', $namespace === '' ? '' : $namespace . ' ', "{\n", implode("\n", $code), "\n}\n";
		}
		echo "// end of stubs\n";
	});
	"""#
}

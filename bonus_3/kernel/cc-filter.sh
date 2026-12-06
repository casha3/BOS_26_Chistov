#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Обёртка компилятора для сборки внешнего модуля entropymon.
#
# На Astra Linux ядро может быть собрано точной сборкой gcc (например,
# 8.3.0-6+b1), а в системе стоять другая сборка того же gcc (8.3.0-6.astra2).
# Kbuild передаёт -fplugin=.../stackleak_plugin.so и structleak_plugin.so,
# собранные под ABI исходного компилятора, из-за чего cc1 падает с
# "incompatible gcc/plugin versions". Для внешнего модуля эти плагины не
# нужны: убираем только их флаги, все остальные аргументы передаём как есть.

args=()
skip_next=0

for arg in "$@"; do
	if [ "$skip_next" = "1" ]; then
		skip_next=0
		continue
	fi
	case "$arg" in
	-fplugin=*|-fplugin-arg-*)
		;;
	-fplugin)
		skip_next=1
		;;
	*)
		args+=("$arg")
		;;
	esac
done

exec gcc "${args[@]}"

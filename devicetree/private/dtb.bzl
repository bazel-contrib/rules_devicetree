# Copyright (C) 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#       http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Builds device tree blobs."""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@rules_cc//cc:action_names.bzl", "ACTION_NAMES")
load(
    "@rules_cc//cc:find_cc_toolchain.bzl",
    "find_cc_toolchain",
    "use_cc_toolchain",
)
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load(":base_dtb_info.bzl", "BaseDtbInfo")
load(":devicetree_info.bzl", "DevicetreeInfo")
load(":utils.bzl", "utils")

visibility("//devicetree/...")

def _split_sources(srcs, src_extensions):
    """Split the list of `srcs`.

    Args:
        srcs: ctx.attr.srcs
        src_extensions: accepted extensions of the single source file

    Returns:
        struct of these fields:

        *   src: the single source file
        *   include_files: other include files
    """
    sources = []
    include_files = []
    for file in srcs:
        if file.extension not in src_extensions:
            include_files.append(file)
        else:
            sources.append(file)

    if len(sources) != 1:
        fail("Expect exactly one {} file in srcs, got {}".format(
            " or ".join(["." + ext for ext in src_extensions]),
            sources,
        ))

    return struct(
        src = sources[0],
        include_files = include_files,
    )

def _get_preprocessor_executable(ctx, cc_toolchain):
    # preprocessor_executable is deprecated because tool_path() is deprecated
    # in favor of action_configs().
    # https://github.com/bazelbuild/bazel/issues/8438#issuecomment-1523519395
    # So use get_tool_for_action().
    # However, we don't have an action purely for preprocessing. The closest we
    # have is preprocess_assemble.

    feature_configuration = cc_common.configure_features(
        ctx = ctx,
        cc_toolchain = cc_toolchain,
    )
    preprocessor_executable = cc_common.get_tool_for_action(
        feature_configuration = feature_configuration,
        action_name = ACTION_NAMES.preprocess_assemble,
    )
    if not preprocessor_executable or "DUMMY_GCC_TOOL" in preprocessor_executable:
        fail("""DT preprocessing is enabled, but no preprocessor is found in CC toolchain.
    Please register an action_config() for the action ACTION_NAMES.preprocess_assemble.""")

    return preprocessor_executable

def _check_preprocessopts_are_used(default_preprocessopts, preprocessopts, reason, remedy):
    """Fails if preprocessor flags are set but the source is not preprocessed.

    Silently dropping the flags would build a devicetree that does not match
    what they ask for, so this is an error rather than a no-op.

    Args:
        default_preprocessopts: `default_preprocessopts` of the resolved
            devicetree toolchain
        preprocessopts: the `preprocessopts` attribute of the rule
        reason: why the source file is not preprocessed
        remedy: how to resolve the error
    """
    specified = []
    if default_preprocessopts:
        specified.append("devicetree_toolchain(default_preprocessopts = {})".format(
            default_preprocessopts,
        ))
    if preprocessopts:
        specified.append("preprocessopts = {}".format(preprocessopts))

    if not specified:
        return

    fail("{} specified, but {}, so the flags would be ignored. {}".format(
        " and ".join(specified),
        reason,
        remedy,
    ))

def _preprocess(
        ctx,
        support_preprocess,
        src,
        # buildifier: disable=unused-variable
        include_files,
        out_attr,
        out_extension,
        default_preprocessopts,
        preprocessopts,
        deps):
    # Don't preprocess if:
    # - It is disabled in devicetree_toolchain()
    # - For the autodetected devicetree toolchain, no C toolchain is found
    if support_preprocess == False:
        _check_preprocessopts_are_used(
            default_preprocessopts,
            preprocessopts,
            "the resolved devicetree toolchain sets preprocess = False",
            "Set devicetree_toolchain(preprocess = True), or remove the flags.",
        )
        return src

    cc_toolchain = find_cc_toolchain(ctx)
    if support_preprocess == None and not cc_toolchain:
        _check_preprocessopts_are_used(
            default_preprocessopts,
            preprocessopts,
            "no CC toolchain is registered and the resolved devicetree " +
            "toolchain leaves preprocessing optional",
            "Register a CC toolchain for the target platform, or remove the flags.",
        )
        return src

    if not cc_toolchain:
        fail("DT preprocessing is enabled, but no CC toolchain is found. Please register a CC toolchain.")

    preprocessor_executable = _get_preprocessor_executable(ctx, cc_toolchain)

    src_extension = paths.split_extension(src.path)[1]  # ".dts" or ".dtso"
    if out_attr:
        out_name = paths.replace_extension(out_attr, ".tmp" + src_extension)
    elif ctx.label.name.endswith("." + out_extension):
        out_name = ctx.label.name.removesuffix("." + out_extension) + ".tmp" + src_extension
    else:
        out_name = ctx.label.name + ".tmp" + src_extension

    out = ctx.actions.declare_file(out_name)

    args = ctx.actions.args()

    # Only run the preprocessor
    args.add("-E")

    # Handle include dirs
    args.add("-nostdinc")
    args.add_all(
        depset(transitive = [target[DevicetreeInfo].includes for target in deps]),
        before_each = "-I",
        expand_directories = False,
    )

    # Handle defines. These come before the user flags so that `-undef` does
    # not discard the definitions in the flags below.
    args.add_all(["-undef", "-D__DTS__"])

    # User flags. The rule's flags come last so a target can override the
    # toolchain defaults.
    args.add_all(default_preprocessopts)
    args.add_all(preprocessopts)

    # Treat input files as "assembler-with-cpp"
    args.add_all(["-x", "assembler-with-cpp"])

    # Output file
    args.add_all(["-o", out])

    # Input
    args.add(src)

    ctx.actions.run(
        executable = preprocessor_executable,
        inputs = depset(
            [src] + include_files,
            transitive = [
                target[DevicetreeInfo].hdrs
                for target in deps
            ],
        ),
        tools = cc_toolchain.all_files,
        outputs = [out],
        mnemonic = "DtPreprocess",
        progress_message = "Preprocessing %{label}",
        arguments = [args],
    )

    return out

def _dtc(
        ctx,
        src,
        include_files,
        generate_symbols,
        out_attr,
        out_extension,
        dtcopts,
        devicetree_toolchain_info,
        deps):
    """Invokes dtc.

    Args:
        ctx: ctx
        src: The single source file
        include_files: extra inputs to the action
        generate_symbols: whether to generate symbols
        out_attr: the `out` attribute of the rule
        out_extension: extension of output file without the dot
        dtcopts: list of flags to dtc
        devicetree_toolchain_info: `DevicetreeToolchainInfo` of resolved toolchain
        deps: list of Targets in deps

    Returns:
        the output file
    """
    out_name = out_attr or utils.maybe_add_suffix(ctx.label.name, "." + out_extension)
    if not out_name.endswith("." + out_extension):
        fail("out does not end with `.{}`".format(out_extension))

    utils.check_tool_exists(devicetree_toolchain_info, "dtc")

    out = ctx.actions.declare_file(out_name)
    args = ctx.actions.args()
    args.add_all(devicetree_toolchain_info.default_dtcopts)
    args.add_all(dtcopts)

    args.add_all(
        depset(transitive = [target[DevicetreeInfo].includes for target in deps]),
        before_each = "-i",
        expand_directories = False,
    )

    if generate_symbols:
        args.add("-@")
    args.add("-o", out)
    args.add(src)
    ctx.actions.run(
        executable = devicetree_toolchain_info.dtc,
        arguments = [args],
        inputs = depset(
            [src] + include_files,
            transitive = [
                target[DevicetreeInfo].hdrs
                for target in deps
            ],
        ),
        outputs = [out],
        mnemonic = "Dtc",
        progress_message = "Building {} %{{label}}".format(out_extension.upper()),
    )
    return out

def _dtb_impl(ctx):
    devicetree_toolchain_info = ctx.toolchains["//devicetree:toolchain_type"].devicetree_toolchain_info
    split_sources = _split_sources(ctx.files.srcs, ["dts", "dtb"])
    src = split_sources.src
    from_dtb = src.extension == "dtb"

    if from_dtb:
        # A compiled blob is rewritten by `dtc`, typically to add padding or
        # alignment that `fdtoverlay` strips. `dtc` detects the input format
        # from the blob itself, so no `-I` is passed. An `-I dts` in
        # `default_dtcopts` is deliberately not overridden here; that is a
        # toolchain misconfiguration for a `.dtb` source, and `dtcopts` can
        # set `-I dtb` since it comes after the defaults. It cannot be
        # preprocessed, so `preprocessopts` would be silently dropped.
        # `default_preprocessopts` of the toolchain are ignored on purpose, as
        # they are meant for `.dts` sources.
        if ctx.attr.preprocessopts:
            fail("preprocessopts = {} specified, but {} is a .dtb, which cannot be preprocessed.".format(
                ctx.attr.preprocessopts,
                src.short_path,
            ))

        # Whether the output has symbols is decided by the input blob, so
        # `-@` would be misleading at best. What `dtc` does with it depends
        # on the version: 1.7.2 ignores it, 1.8 restores labels from
        # `__symbols__` and warns for each one. Fail instead.
        if ctx.attr.generate_symbols:
            fail("generate_symbols = True specified, but {} is a .dtb, whose symbols come from the input. Set generate_symbols on the target that builds it instead.".format(
                src.short_path,
            ))
        preprocessed = src
    else:
        preprocessed = _preprocess(
            ctx = ctx,
            support_preprocess = devicetree_toolchain_info.preprocess,
            src = src,
            include_files = split_sources.include_files,
            out_attr = ctx.attr.out,
            out_extension = "dtb",
            default_preprocessopts = devicetree_toolchain_info.default_preprocessopts,
            preprocessopts = ctx.attr.preprocessopts,
            deps = ctx.attr.deps,
        )
    out = _dtc(
        ctx = ctx,
        src = preprocessed,
        include_files = split_sources.include_files,
        generate_symbols = ctx.attr.generate_symbols,
        out_attr = ctx.attr.out,
        out_extension = "dtb",
        dtcopts = ctx.attr.dtcopts,
        devicetree_toolchain_info = devicetree_toolchain_info,
        deps = ctx.attr.deps,
    )

    providers = [DefaultInfo(files = depset([out]))]
    if from_dtb:
        # Whether the output has symbols is decided by the input blob, not by
        # `generate_symbols`, so forward what is known about the input.
        base_dtb_targets = [target for target in ctx.attr.srcs if BaseDtbInfo in target]
        if len(base_dtb_targets) > 1:
            fail("Expect at most one target with BaseDtbInfo in srcs, got {}".format(
                [target.label for target in base_dtb_targets],
            ))
        providers.extend([target[BaseDtbInfo] for target in base_dtb_targets])
    else:
        providers.append(BaseDtbInfo(
            generate_symbols = ctx.attr.generate_symbols,
        ))
    return providers

dtb = rule(
    doc = """Build a base devicetree blob (DTB).

        Example:

        ```starlark
        dtb(
            name = "foo",
            srcs = ["foo.dts"],
        )
        ```
""",
    implementation = _dtb_impl,
    attrs = {
        "deps": attr.label_list(
            doc = """List of [`devicetree_library()`](../devicetree_library.bzl/devicetree_library) targets for `.dtsi` and `.h` inclusion.

                Order matters. See
                [`devicetree_library(includes=)`](../devicetree_library.bzl/devicetree_library)
                for details about ordering of include directories.
            """,
            providers = [DevicetreeInfo],
        ),
        "dtcopts": attr.string_list(doc = "List of flags to dtc."),
        "generate_symbols": attr.bool(doc = """Enable generation of symbols (-@).

            This is necessary if you are applying overlays on top of it.

            Setting this on a `.dtb` source is an error; whether the output
            has symbols is decided by the input.
        """),
        "out": attr.string(
            doc = """Output file name. This should end with `.dtb`.

                Default is `name + ".dtb"`, if name does not end with `.dtb`;
                otherwise `name`.
            """,
        ),
        "preprocessopts": attr.string_list(doc = """List of flags to the C preprocessor.

            These are appended after
            [`devicetree_toolchain(default_preprocessopts=)`](../toolchain.bzl/devicetree_toolchain).

            Setting this when
            [preprocessing](https://github.com/bazel-contrib/rules_devicetree/blob/main/docs/configuring_toolchain.md#supporting-c-preprocessor-directives)
            is not enabled is an error, because the flags would be silently
            dropped. Setting it on a `.dtb` source is an error for the same
            reason, as a blob is never preprocessed. `default_preprocessopts`
            of the toolchain are ignored for a `.dtb` source.
        """),
        "srcs": attr.label_list(
            doc = """List of sources.

            There must be exactly one `.dts` file, or exactly one `.dtb` file.

            `.dtsi` and `.h` files in the same directory or subdirectories may
            also be specified if you do not need extra search directories
            (`-i` option to `dtc`). If you do need to pair search
            directories with `.dtsi` and `.h` files, use
            [`devicetree_library()`](../devicetree_library.bzl/devicetree_library)
            and add them to [`deps`](../dtb.bzl/dtb). Neither has any effect
            on a `.dtb` source.

            A `.dtb` file is rewritten with `dtc` and `dtcopts`. This is how
            to add padding (`-p`) or alignment (`-a`) to the output of
            [`dtb_composite()`](../dtb_composite.bzl/dtb_composite), which
            `fdtoverlay` packs, or to a prebuilt blob. It is not preprocessed,
            so `preprocessopts` is an error. `dtc` detects the input format
            from the blob, so if `default_dtcopts` of the toolchain sets
            `-I dts`, override it with `dtcopts = ["-I", "dtb", ...]`.
            `generate_symbols` must not be set on it; whether the output has
            symbols is decided by the input, whose `BaseDtbInfo` is forwarded.
            A `.dtb` without one, such as a `dtb_composite()` output or a
            prebuilt blob, yields none, so `dtb_composite()` cannot check
            `generate_symbols` on it early.
        """,
            allow_files = [".dts", ".dtb", ".dtsi", ".h"],
        ),
    },
    toolchains = [
        "//devicetree:toolchain_type",
    ] + use_cc_toolchain(mandatory = False),
    fragments = ["cpp"],
)

def _dtbo_impl(ctx):
    devicetree_toolchain_info = ctx.toolchains["//devicetree:toolchain_type"].devicetree_toolchain_info
    split_sources = _split_sources(ctx.files.srcs, ["dtso"])

    preprocessed = _preprocess(
        ctx = ctx,
        support_preprocess = devicetree_toolchain_info.preprocess,
        src = split_sources.src,
        include_files = split_sources.include_files,
        out_attr = ctx.attr.out,
        out_extension = "dtb",
        default_preprocessopts = devicetree_toolchain_info.default_preprocessopts,
        preprocessopts = ctx.attr.preprocessopts,
        deps = ctx.attr.deps,
    )
    out = _dtc(
        ctx = ctx,
        src = preprocessed,
        include_files = split_sources.include_files,
        generate_symbols = False,
        out_attr = ctx.attr.out,
        out_extension = "dtbo",
        dtcopts = ctx.attr.dtcopts,
        devicetree_toolchain_info = devicetree_toolchain_info,
        deps = ctx.attr.deps,
    )
    return [
        DefaultInfo(files = depset([out])),
    ]

dtbo = rule(
    doc = """Build a base devicetree blob overlay (DTBO).

        Example:

        ```starlark
        dtbo(
            name = "baz",
            srcs = ["baz.dtso"],
        )
        ```
""",
    implementation = _dtbo_impl,
    attrs = {
        "deps": attr.label_list(
            doc = """List of [`devicetree_library()`](../devicetree_library.bzl/devicetree_library) targets for `.dtsi` and `.h` inclusion.

                Order matters. See
                [`devicetree_library(includes=)`](../devicetree_library.bzl/devicetree_library)
                for details about ordering of include directories.
            """,
            providers = [DevicetreeInfo],
        ),
        "dtcopts": attr.string_list(doc = "List of flags to dtc."),
        "out": attr.string(
            doc = """Output file name. This should end with `.dtbo`.

                Default is `name + ".dtbo"`, if name does not end with `.dtbo`;
                otherwise `name`.
            """,
        ),
        "preprocessopts": attr.string_list(doc = """List of flags to the C preprocessor.

            These are appended after
            [`devicetree_toolchain(default_preprocessopts=)`](../toolchain.bzl/devicetree_toolchain).

            Setting this when
            [preprocessing](https://github.com/bazel-contrib/rules_devicetree/blob/main/docs/configuring_toolchain.md#supporting-c-preprocessor-directives)
            is not enabled is an error, because the flags would be silently
            dropped.
        """),
        "srcs": attr.label_list(
            doc = """List of sources.

            There must be exactly one `.dtso` file.

            `.dtsi` and `.h` files in the same directory or subdirectories may
            also be specified if you do not need extra search directories
            (`-i` option to `dtc`). If you do need to pair search
            directories with `.dtsi` and `.h` files, use
            [`devicetree_library()`](../devicetree_library.bzl/devicetree_library)
            and add them to [`deps`](../dtbo.bzl/dtbo).
        """,
            allow_files = [".dtso", ".dtsi", ".h"],
        ),
    },
    toolchains = [
        "//devicetree:toolchain_type",
    ] + use_cc_toolchain(mandatory = False),
    fragments = ["cpp"],
)

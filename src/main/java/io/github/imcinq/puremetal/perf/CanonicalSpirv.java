package io.github.imcinq.puremetal.perf;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Canonical form of a SPIR-V module, for comparing programs independent of names and ids. Debug and naming instructions are dropped, the remaining result ids
 * are renumbered densely in order of first appearance and the header bound is rewritten; everything else (every type, constant, decoration and instruction of
 * the program, in its order) is kept word for word. Two modules have the same canonical form only when they are the same program up to id numbering.
 *
 * <p>Fail closed: an opcode this class has no operand layout for, a layout that does not consume the instruction exactly, an operand id nobody defines, an id
 * defined twice or any structural oddity throws {@link IllegalArgumentException}. Nothing is guessed; callers treat an exception as "not proven".
 *
 * <p>Layout letters: T result type id, R result id, I id, L one literal word, S literal string, i all remaining words are ids, l all remaining words are
 * literals, m an optional memory access or image operands mask (then literals for a plain memory access, ids for image operands), P (id, id) pairs.
 */
public final class CanonicalSpirv {
    private static final int MAGIC = 0x07230203;
    private static final int HEADER = 5;
    private static final int OP_EXT_INST_IMPORT = 11;
    private static final int OP_EXT_INST = 12;
    private static final int OP_TYPE_INT = 21;
    private static final int OP_SWITCH = 251;
    private static final int OP_LOAD = 61;
    private static final int OP_STORE = 62;
    /** Instructions that only carry names, source text or line information; dropped (OpExtInst of a NonSemantic set is dropped separately). */
    private static final Set<Integer> DROPPED = Set.of(2, 3, 4, 5, 6, 7, 8, 317, 330);
    private static final Map<Integer, String> LAYOUT = new HashMap<>();

    private static void layout(final String pattern, final int... opcodes) {
        for (int opcode : opcodes) {
            if (LAYOUT.put(opcode, pattern) != null) {
                throw new IllegalStateException("duplicate layout for opcode " + opcode);
            }
        }
    }

    static {
        layout("", 0, 56, 218, 219, 252, 253, 255, 5380, 4416);
        layout("TR", 1, 41, 42, 46, 48, 49, 55);
        layout("S", 10);
        layout("RS", 11);
        layout("LL", 14);
        layout("LISi", 15);
        layout("ILl", 16);
        layout("L", 17);
        layout("R", 19, 20, 26, 248);
        layout("RLL", 21);
        layout("Rl", 22);
        layout("RIL", 23, 24);
        layout("RIl", 25);
        layout("RI", 27, 29);
        layout("RII", 28);
        layout("Ri", 30, 33);
        layout("RLI", 32);
        layout("TRl", 43, 50);
        layout("TRi", 44, 51);
        layout("TRLLL", 45);
        layout("TRLI", 54);
        layout("TRIi", 57, 65, 66);
        layout("TRi", 80);
        layout("TRLi", 59);
        layout("TRIII", 60, 78, 169);
        layout("TRIL", 68);
        layout("ILl", 71);
        layout("ILLl", 72);
        layout("TRII", 77, 86, 103, 105, 128, 129, 130, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151,
            152, 164, 165, 166, 167, 170, 171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191, 194, 195, 196,
            197, 198, 199);
        layout("TRIIl", 79);
        layout("TRIl", 81);
        layout("TRIIl", 82);
        layout("TRI", 83, 84, 100, 101, 102, 104, 106, 107, 109, 110, 111, 112, 113, 114, 115, 116, 124, 126, 127, 154, 155, 156, 157, 168, 200, 204, 205, 207, 208,
            209, 210, 211, 212, 213, 214, 215);
        layout("TRIIm", 87, 88, 91, 92, 95, 98);
        layout("TRIIIm", 89, 90, 93, 94, 96, 97);
        layout("IIIm", 99);
        layout("TRIIII", 201);
        layout("TRIII", 202, 203);
        layout("III", 224);
        layout("II", 225);
        layout("TRP", 245);
        layout("IILl", 246);
        layout("IL", 247);
        layout("I", 249, 254);
        layout("IIIl", 250);
    }

    private CanonicalSpirv() {
    }

    /** Hex SHA-256 of the canonical form of a SPIR-V module given as bytes (as shaderc returns them, host byte order, must carry the little endian magic). */
    public static String hash(final ByteBuffer module) {
        ByteBuffer copy = module.duplicate().order(ByteOrder.LITTLE_ENDIAN);
        if (copy.remaining() % 4 != 0) {
            throw new IllegalArgumentException("SPIR-V size is not a whole number of words");
        }
        int[] words = new int[copy.remaining() / 4];
        copy.asIntBuffer().get(words);
        return hash(words);
    }

    public static String hash(final int[] words) {
        int[] canonical = canonicalize(words);
        ByteBuffer bytes = ByteBuffer.allocate(canonical.length * 4).order(ByteOrder.LITTLE_ENDIAN);
        bytes.asIntBuffer().put(canonical);
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes.array()));
        } catch (java.security.NoSuchAlgorithmException impossible) {
            throw new IllegalStateException(impossible);
        }
    }

    /** One kept instruction with the positions (relative to the module words) of its id operands, result id first. */
    private record Instruction(int start, int count, int opcode, List<Integer> idPositions, int resultPosition) {
    }

    public static int[] canonicalize(final int[] words) {
        if (words.length < HEADER || words[0] != MAGIC) {
            throw new IllegalArgumentException("not a SPIR-V module");
        }
        Set<Integer> nonSemanticSets = new HashSet<>();
        Set<Integer> glslSets = new HashSet<>();
        List<int[]> raw = new ArrayList<>();
        for (int at = HEADER; at < words.length; ) {
            int count = words[at] >>> 16;
            int opcode = words[at] & 0xffff;
            if (count == 0 || at + count > words.length) {
                throw new IllegalArgumentException("bad instruction length at word " + at);
            }
            if (opcode == OP_EXT_INST_IMPORT) {
                String name = string(words, at + 2, at + count);
                if (name.startsWith("NonSemantic.")) {
                    nonSemanticSets.add(words[at + 1]);
                    at += count;
                    continue;
                }
                if (name.equals("GLSL.std.450")) {
                    glslSets.add(words[at + 1]);
                }
            }
            if (DROPPED.contains(opcode)) {
                at += count;
                continue;
            }
            if (opcode == OP_EXT_INST) {
                if (count < 5) {
                    throw new IllegalArgumentException("short OpExtInst");
                }
                if (nonSemanticSets.contains(words[at + 3])) {
                    at += count;
                    continue;
                }
            }
            raw.add(new int[] {at, count, opcode});
            at += count;
        }
        // What OpSwitch needs: the width of the selector's integer type (its case literals are that many words wide).
        Map<Integer, Integer> intWidth = new HashMap<>();
        Map<Integer, Integer> typeOf = new HashMap<>();
        for (int[] instruction : raw) {
            int at = instruction[0];
            if (instruction[2] == OP_TYPE_INT && instruction[1] == 4) {
                intWidth.put(words[at + 1], words[at + 2]);
            } else if (patternOf(instruction[2]) != null && patternOf(instruction[2]).startsWith("TR") && instruction[1] >= 3) {
                typeOf.put(words[at + 2], words[at + 1]);
            }
        }
        List<Instruction> parsed = new ArrayList<>();
        Set<Integer> defined = new HashSet<>();
        for (int[] entry : raw) {
            Instruction instruction = parse(words, entry[0], entry[1], entry[2], intWidth, typeOf);
            if (instruction.resultPosition() >= 0 && !defined.add(words[instruction.resultPosition()])) {
                throw new IllegalArgumentException("id " + words[instruction.resultPosition()] + " defined twice");
            }
            parsed.add(instruction);
        }
        List<Instruction> kept = reorderDeclarations(words, prune(words, parsed, glslSets));
        defined.clear();
        for (Instruction instruction : kept) {
            if (instruction.resultPosition() >= 0) {
                defined.add(words[instruction.resultPosition()]);
            }
        }
        Map<Integer, Integer> renumbered = new HashMap<>();
        int[] out = new int[words.length];
        int length = HEADER;
        System.arraycopy(words, 0, out, 0, HEADER);
        for (Instruction instruction : kept) {
            System.arraycopy(words, instruction.start(), out, length, instruction.count());
            for (int position : instruction.idPositions()) {
                int old = words[position];
                if (!defined.contains(old)) {
                    throw new IllegalArgumentException("id " + old + " is used but not defined (or only by a dropped instruction)");
                }
                int next = renumbered.size() + 1;
                Integer mapped = renumbered.putIfAbsent(old, next);
                out[length + position - instruction.start()] = mapped == null ? next : mapped;
            }
            length += instruction.count();
        }
        if (renumbered.size() != defined.size()) {
            // A defined id nothing refers to is still a word of the program (its result slot is listed in idPositions), so this cannot differ.
            throw new IllegalArgumentException("renumbering did not reach every defined id");
        }
        out[3] = renumbered.size() + 1;
        int[] result = new int[length];
        System.arraycopy(out, 0, result, 0, length);
        return result;
    }

    /** Side-effect-free value opcodes whose unused results may be removed (integer division and modulo, carries, derivatives, calls and image operations are not here). */
    private static final Set<Integer> PURE = new HashSet<>();

    static {
        for (int[] range : new int[][] {{77, 84}, {109, 116}, {124, 124}, {126, 133}, {136, 136}, {140, 148}, {154, 157}, {164, 168}, {169, 169}, {170, 191}, {194, 205}}) {
            for (int op = range[0]; op <= range[1]; op++) {
                PURE.add(op);
            }
        }
    }

    private static final Set<Integer> MODULE_VALUES = Set.of(1, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 32, 33, 41, 42, 43, 44, 46, 48, 49, 50, 51);
    /** GLSL.std.450 instructions with pointer operands (Modf, Frexp) or needing the pipeline (InterpolateAt*): never removed. */
    private static final Set<Integer> EXT_KEPT = Set.of(35, 51, 76, 77, 78);
    private static final int FUNCTION_STORAGE = 7;
    private static final int PRIVATE_STORAGE = 6;
    /** Uniform blocks and push constants are read only: loading from them has no side effect (inputs, images, buffers and workgroup memory stay untouched). */
    private static final int UNIFORM_STORAGE = 2;
    private static final int PUSH_CONSTANT_STORAGE = 9;

    /**
     * Conservative dead code removal on an unoptimized module: instructions whose result nothing uses, if they are on the side-effect-free allowlist, Function
     * variables that are only ever stored to (with those stores and the access chains into them), module level types and constants nothing refers to, and
     * the decorations of removed ids. Every doubt keeps the instruction, which can only make two modules differ (a refusal), never make different programs equal.
     */
    private static List<Instruction> prune(final int[] w, final List<Instruction> input, final Set<Integer> glsl) {
        int n = input.size();
        boolean[] gone = new boolean[n];
        Map<Integer, Integer> storage = new HashMap<>(), root = new HashMap<>();
        for (Instruction in : input) {
            int start = in.start();
            if (in.opcode() == 59) {
                storage.put(w[start + 2], w[start + 3]);
                root.put(w[start + 2], w[start + 2]);
            } else if ((in.opcode() == 65 || in.opcode() == 66) && root.containsKey(w[start + 3])) {
                root.put(w[start + 2], root.get(w[start + 3]));
            }
        }
        boolean changed = true;
        while (changed) {
            changed = false;
            Map<Integer, Integer> uses = new HashMap<>();
            Map<Integer, List<Integer>> users = new HashMap<>();
            for (int i = 0; i < n; i++) {
                Instruction in = input.get(i);
                if (gone[i] || in.opcode() == 71 || in.opcode() == 72) {
                    continue;
                }
                for (int position : in.idPositions()) {
                    if (position != in.resultPosition()) {
                        uses.merge(w[position], 1, Integer::sum);
                        users.computeIfAbsent(w[position], k -> new ArrayList<>()).add(i);
                    }
                }
            }
            for (int i = n - 1; i >= 0; i--) {
                Instruction in = input.get(i);
                if (gone[i] || in.resultPosition() < 0 || uses.getOrDefault(w[in.resultPosition()], 0) != 0) {
                    continue;
                }
                int start = in.start();
                boolean removable;
                switch (in.opcode()) {
                    case OP_LOAD -> removable = localPointer(root, storage, w[start + 3]) && (in.count() == 4 || (w[start + 4] & 1) == 0);
                    case 65, 66 -> removable = localPointer(root, storage, w[start + 3]);
                    case OP_EXT_INST -> removable = glsl.contains(w[start + 3]) && !EXT_KEPT.contains(w[start + 4]);
                    default -> removable = PURE.contains(in.opcode());
                }
                if (removable) {
                    gone[i] = true;
                    changed = true;
                }
            }
            // Function variables that are only stored to.
            for (int i = 0; i < n; i++) {
                Instruction in = input.get(i);
                if (gone[i] || in.opcode() != 59 || w[in.start() + 3] != FUNCTION_STORAGE) {
                    continue;
                }
                List<Integer> doomed = new ArrayList<>();
                if (storeOnly(w, input, users, w[in.start() + 2], doomed, 0)) {
                    gone[i] = true;
                    for (int d : doomed) {
                        gone[d] = true;
                    }
                    changed = true;
                }
            }
        }
        // Module level types and constants nothing refers to any more.
        changed = true;
        while (changed) {
            changed = false;
            Map<Integer, Integer> uses = new HashMap<>();
            for (int i = 0; i < n; i++) {
                Instruction in = input.get(i);
                if (gone[i] || in.opcode() == 71 || in.opcode() == 72) {
                    continue;
                }
                for (int position : in.idPositions()) {
                    if (position != in.resultPosition()) {
                        uses.merge(w[position], 1, Integer::sum);
                    }
                }
            }
            for (int i = 0; i < n; i++) {
                Instruction in = input.get(i);
                if (!gone[i] && MODULE_VALUES.contains(in.opcode()) && uses.getOrDefault(w[in.resultPosition()], 0) == 0) {
                    gone[i] = true;
                    changed = true;
                }
            }
        }
        Set<Integer> removedIds = new HashSet<>();
        for (int i = 0; i < n; i++) {
            if (gone[i] && input.get(i).resultPosition() >= 0) {
                removedIds.add(w[input.get(i).resultPosition()]);
            }
        }
        List<Instruction> kept = new ArrayList<>();
        for (int i = 0; i < n; i++) {
            Instruction in = input.get(i);
            boolean decoration = in.opcode() == 71 || in.opcode() == 72;
            if (!gone[i] && !(decoration && removedIds.contains(w[in.start() + 1]))) {
                kept.add(in);
            }
        }
        return kept;
    }

    /** A pointer into a Function, Private, Uniform block or PushConstant variable (never an input, image, storage buffer or an unknown pointer such as a parameter). */
    private static boolean localPointer(final Map<Integer, Integer> root, final Map<Integer, Integer> storage, final int pointer) {
        Integer variable = root.get(pointer);
        Integer cls = variable == null ? null : storage.get(variable);
        return cls != null && (cls == FUNCTION_STORAGE || cls == PRIVATE_STORAGE || cls == UNIFORM_STORAGE || cls == PUSH_CONSTANT_STORAGE);
    }

    /** True when every use of {@code id} is a plain store through it or an access chain from it whose own uses are such stores; the users are collected in doomed. */
    private static boolean storeOnly(final int[] w, final List<Instruction> input, final Map<Integer, List<Integer>> users, final int id, final List<Integer> doomed,
        final int depth) {
        if (depth > 8) {
            return false;
        }
        for (int user : users.getOrDefault(id, List.of())) {
            Instruction in = input.get(user);
            int start = in.start();
            if (in.opcode() == 62 && w[start + 1] == id && w[start + 2] != id && (in.count() == 3 || (w[start + 3] & 1) == 0)) {
                doomed.add(user);
            } else if ((in.opcode() == 65 || in.opcode() == 66) && w[start + 3] == id && !indexUses(w, in, id)
                && storeOnly(w, input, users, w[start + 2], doomed, depth + 1)) {
                doomed.add(user);
            } else {
                return false;
            }
        }
        return true;
    }

    private static boolean indexUses(final int[] w, final Instruction in, final int id) {
        for (int p = in.start() + 4; p < in.start() + in.count(); p++) {
            if (w[p] == id) {
                return true;
            }
        }
        return false;
    }

    private static boolean declaration(final int opcode) {
        return opcode == 1 || (opcode >= 19 && opcode <= 33) || (opcode >= 41 && opcode <= 51) || opcode == 59;
    }

    /**
     * Puts the module level declarations (types, constants, global variables) into one canonical order: global variables first in their own order, then
     * whatever the functions use first, each preceded by what it depends on, then the rest. The order of declarations carries no meaning in SPIR-V, but the
     * compiler emits them in order of first use, which dead code (removed above) can move.
     */
    private static List<Instruction> reorderDeclarations(final int[] w, final List<Instruction> kept) {
        int first = -1;
        int functions = kept.size();
        for (int i = 0; i < kept.size(); i++) {
            int op = kept.get(i).opcode();
            if (op == 54 && functions == kept.size()) {
                functions = i;
            }
            if (first < 0 && declaration(op)) {
                first = i;
            }
        }
        if (first < 0 || first >= functions) {
            return kept;
        }
        Map<Integer, Instruction> byId = new HashMap<>();
        for (int i = first; i < functions; i++) {
            Instruction in = kept.get(i);
            if (!declaration(in.opcode())) {
                throw new IllegalArgumentException("opcode " + in.opcode() + " inside the declaration block");
            }
            byId.put(w[in.resultPosition()], in);
        }
        List<Instruction> ordered = new ArrayList<>();
        Set<Instruction> done = new HashSet<>();
        for (int i = first; i < functions; i++) {
            if (kept.get(i).opcode() == 59) {
                emit(w, kept.get(i), byId, done, ordered);
            }
        }
        for (int i = functions; i < kept.size(); i++) {
            Instruction in = kept.get(i);
            for (int position : in.idPositions()) {
                Instruction dependency = position == in.resultPosition() ? null : byId.get(w[position]);
                if (dependency != null) {
                    emit(w, dependency, byId, done, ordered);
                }
            }
        }
        for (int i = first; i < functions; i++) {
            emit(w, kept.get(i), byId, done, ordered);
        }
        List<Instruction> result = new ArrayList<>(kept.subList(0, first));
        result.addAll(ordered);
        result.addAll(kept.subList(functions, kept.size()));
        return result;
    }

    private static void emit(final int[] w, final Instruction in, final Map<Integer, Instruction> byId, final Set<Instruction> done, final List<Instruction> out) {
        if (!done.add(in)) {
            return;
        }
        for (int position : in.idPositions()) {
            Instruction dependency = position == in.resultPosition() ? null : byId.get(w[position]);
            if (dependency != null) {
                emit(w, dependency, byId, done, out);
            }
        }
        out.add(in);
    }

    /**
     * Applies {@code mapping} to every id of the module (no instruction is dropped), using the same operand layouts as {@link #canonicalize}. For tests: a
     * permutation of the ids must leave a valid module that translates to the same program, which fails if a layout takes a literal for an id or the reverse.
     */
    public static int[] remap(final int[] words, final java.util.function.IntUnaryOperator mapping) {
        int[] out = words.clone();
        Map<Integer, Integer> intWidth = new HashMap<>();
        Map<Integer, Integer> typeOf = new HashMap<>();
        List<int[]> raw = new ArrayList<>();
        for (int at = HEADER; at < words.length; ) {
            int count = words[at] >>> 16;
            int opcode = words[at] & 0xffff;
            if (count == 0 || at + count > words.length) {
                throw new IllegalArgumentException("bad instruction length at word " + at);
            }
            raw.add(new int[] {at, count, opcode});
            if (opcode == OP_TYPE_INT && count == 4) {
                intWidth.put(words[at + 1], words[at + 2]);
            } else if (patternOf(opcode) != null && patternOf(opcode).startsWith("TR") && count >= 3) {
                typeOf.put(words[at + 2], words[at + 1]);
            }
            at += count;
        }
        for (int[] entry : raw) {
            if (DROPPED.contains(entry[2])) {
                continue; // names and debug text reference ids too, but they are not part of the program
            }
            for (int position : parse(words, entry[0], entry[1], entry[2], intWidth, typeOf).idPositions()) {
                out[position] = mapping.applyAsInt(words[position]);
            }
        }
        return out;
    }

    private static String string(final int[] words, final int from, final int to) {
        byte[] bytes = new byte[(to - from) * 4];
        for (int i = from; i < to; i++) {
            for (int b = 0; b < 4; b++) {
                bytes[(i - from) * 4 + b] = (byte) (words[i] >>> (8 * b));
            }
        }
        int end = 0;
        while (end < bytes.length && bytes[end] != 0) {
            end++;
        }
        if (end == bytes.length) {
            throw new IllegalArgumentException("unterminated literal string");
        }
        return new String(bytes, 0, end, StandardCharsets.UTF_8);
    }

    /** Words a literal string at {@code from} occupies (including its NUL terminator word). */
    private static int stringWords(final int[] words, final int from, final int to) {
        for (int i = from; i < to; i++) {
            for (int b = 0; b < 4; b++) {
                if (((words[i] >>> (8 * b)) & 0xff) == 0) {
                    return i - from + 1;
                }
            }
        }
        throw new IllegalArgumentException("unterminated literal string");
    }

    /** The operand layout of an opcode, or null when it has none (then the module is refused). */
    private static String patternOf(final int opcode) {
        return switch (opcode) {
            case OP_EXT_INST -> "TRILi";
            case OP_LOAD -> "TRIm";
            case OP_STORE -> "IIm";
            default -> LAYOUT.get(opcode);
        };
    }

    private static Instruction parse(final int[] words, final int start, final int count, final int opcode, final Map<Integer, Integer> intWidth,
        final Map<Integer, Integer> typeOf) {
        if (opcode == OP_SWITCH) {
            return parseSwitch(words, start, count, intWidth, typeOf);
        }
        String pattern = patternOf(opcode);
        if (pattern == null) {
            throw new IllegalArgumentException("no operand layout for opcode " + opcode);
        }
        int end = start + count;
        int at = start + 1;
        int result = -1;
        List<Integer> ids = new ArrayList<>();
        boolean memory = opcode == OP_LOAD || opcode == OP_STORE;
        for (int p = 0; p < pattern.length(); p++) {
            char c = pattern.charAt(p);
            switch (c) {
                case 'T', 'I' -> {
                    need(at, end);
                    ids.add(at++);
                }
                case 'R' -> {
                    need(at, end);
                    result = at;
                    ids.add(at++);
                }
                case 'L' -> {
                    need(at, end);
                    at++;
                }
                case 'S' -> at += stringWords(words, at, end);
                case 'i' -> {
                    while (at < end) {
                        ids.add(at++);
                    }
                }
                case 'l' -> at = end;
                case 'P' -> {
                    if ((end - at) % 2 != 0) {
                        throw new IllegalArgumentException("odd OpPhi operands");
                    }
                    while (at < end) {
                        ids.add(at++);
                    }
                }
                case 'm' -> {
                    if (at < end) {
                        int mask = words[at++];
                        if (memory) {
                            // Volatile, Aligned (one literal), Nontemporal only; the availability and visibility bits bring ids and are not supported.
                            if ((mask & ~7) != 0 || ((mask & 2) != 0 ? end - at != 1 : at != end)) {
                                throw new IllegalArgumentException("unsupported memory access operands");
                            }
                            at = end;
                        } else {
                            while (at < end) {
                                ids.add(at++);
                            }
                        }
                    }
                }
                default -> throw new IllegalStateException("bad layout letter " + c);
            }
        }
        if (at != end) {
            throw new IllegalArgumentException("opcode " + opcode + " has " + (end - at) + " unexpected operand words");
        }
        // OpExtInst: type, result and set are ids, the instruction number a literal, and every GLSL.std.450 operand an id (pattern TRIL then i).
        return new Instruction(start, count, opcode, ids, result);
    }

    /** OpSwitch: selector id, default label id, then (literal of the selector's width, label id) pairs. An unknown selector width is not guessed. */
    private static Instruction parseSwitch(final int[] words, final int start, final int count, final Map<Integer, Integer> intWidth, final Map<Integer, Integer> typeOf) {
        int end = start + count;
        if (count < 3) {
            throw new IllegalArgumentException("short OpSwitch");
        }
        Integer type = typeOf.get(words[start + 1]);
        Integer width = type == null ? null : intWidth.get(type);
        if (width == null || (width != 32 && width != 64)) {
            throw new IllegalArgumentException("OpSwitch selector type is not a known 32 or 64 bit integer");
        }
        int literalWords = width / 32;
        List<Integer> ids = new ArrayList<>();
        ids.add(start + 1);
        ids.add(start + 2);
        int at = start + 3;
        while (at < end) {
            at += literalWords;
            if (at >= end) {
                throw new IllegalArgumentException("OpSwitch case without a label");
            }
            ids.add(at++);
        }
        return new Instruction(start, count, OP_SWITCH, ids, -1);
    }

    private static void need(final int at, final int end) {
        if (at >= end) {
            throw new IllegalArgumentException("instruction ends before its operands");
        }
    }

    /**
     * Byte-identical SPIR-V except for the literal of {@code OpDecorate <id> Binding|DescriptorSet <n>}: the game renumbers resource bindings in the compiled
     * module after shaderc. Every other word (header, opcodes, word counts, ids, the decorated id and the decoration kind) must match exactly.
     */
    public static boolean sameExceptBindings(java.nio.ByteBuffer actual,java.nio.ByteBuffer exact) {
        var a=actual.duplicate().rewind().order(java.nio.ByteOrder.LITTLE_ENDIAN);
        var b=exact.duplicate().rewind().order(java.nio.ByteOrder.LITTLE_ENDIAN);
        int bytes=a.remaining();
        if(bytes!=b.remaining() || bytes%4!=0 || bytes<20) return false;
        int words=bytes/4,ap=a.position(),bp=b.position();
        for(int i=0;i<5;i++) if(a.getInt(ap+i*4)!=b.getInt(bp+i*4)) return false;
        int i=5;
        while(i<words) {
            int head=a.getInt(ap+i*4);
            if(head!=b.getInt(bp+i*4)) return false;
            int count=head>>>16,opcode=head&0xffff;
            if(count==0 || i+count>words) return false;
            int decoration=count==4 && opcode==71 ? a.getInt(ap+(i+2)*4) : -1;
            boolean binding=(decoration==33 || decoration==34) && decoration==b.getInt(bp+(i+2)*4);
            for(int w=1;w<count;w++) {
                if(binding && w==3) continue;
                if(a.getInt(ap+(i+w)*4)!=b.getInt(bp+(i+w)*4)) return false;
            }
            i+=count;
        }
        return true;
    }
}

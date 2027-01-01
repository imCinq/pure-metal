package io.github.imcinq.puremetal.perf;

import io.github.imcinq.puremetal.MixinHooks;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReferenceArray;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.chunk.RenderSectionRegion;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Leaves out terrain sections that lie behind solid ground. {@code -Dpuremetal.hiddenTerrain=false} turns it off.
 * With Sodium the sections are left out of its draw batches ({@code mixin.hidden.sodium}).
 *
 * <p>Section meshing records which 2x2x2 cells are fully opaque. A background thread cuts the circle around the camera into thin wedges and walks each one
 * outwards in 2 block rings, keeping the set of slopes a sight line can still have. Ground that is solid across the whole wedge takes slopes away; a
 * section is kept when any slope left passes through its box. The ground is shrunk by a margin first, which makes the answer hold for every camera within
 * that distance: small while standing still (more is found), larger the faster the camera moves. Outside it, or once solid ground went away, everything is drawn until the next answer.
 *
 * <p>{@code tools/hidden_terrain_prototype.c} is the same method with a check against real sight lines.
 */
public final class HiddenTerrain {
    public static final boolean ENABLED = Boolean.parseBoolean(System.getProperty("puremetal.hiddenTerrain", "true"));
    /** Numbers in the log every two seconds: benchmarks and {@code -Dpuremetal.hiddenTerrainLog=true} only. */
    private static final boolean LOG = Boolean.getBoolean("puremetal.hiddenTerrainLog") || System.getProperty("puremetal.bench") != null;
    /** Runtime switch for {@code -Dpuremetal.benchAB=hiddenTerrain}; the background work goes on either way. */
    public static volatile boolean active = true;

    private static final Logger LOGGER = LoggerFactory.getLogger("puremetal");
    private static final double MIN_MARGIN = 0.5, MAX_MARGIN = 4.0;
    /** View bobbing moves the eye a little without moving the camera position. */
    private static final double BOB = 0.15;
    /** Plants stand off the middle of their block and sway with Shaders: a mesh reaches a little out of its section. */
    private static final double OVERHANG = 0.4;
    private static final int CELL = 2, LEVELS = 192, WORDS = 3, MAX_SECTIONS = 24;
    private static final int WEDGES = 1024, BINS = 1024, BIN_WORDS = BINS / 64;
    private static final int RADIUS = 33, GRID = 2 * RADIUS + 1, GRID_CELLS = GRID * 8, REACH = RADIUS * 16;
    private static final int STORE = 128;
    private static final int THREADS = 3;

    /** Made with the first search, so that nothing of it exists while this is off. */
    private static final class Tools {
        static final ExecutorService HELPERS = Executors.newFixedThreadPool(THREADS - 1, task -> {
            Thread t = new Thread(task, "Pure Metal Hidden Terrain Helper");
            t.setDaemon(true);
            return t;
        });
        static final double[] COS = new double[WEDGES + 1], SIN = new double[WEDGES + 1];

        static {
            for (int i = 0; i <= WEDGES; i++) {
                COS[i] = Math.cos(2 * Math.PI * i / WEDGES);
                SIN[i] = Math.sin(2 * Math.PI * i / WEDGES);
            }
        }
    }

    /** One chunk: a bit per solid cell, 8x8 cells wide, and which sections have been looked at. */
    private static final class Column {
        final int x, z;
        final long[] solid = new long[64 * WORDS];
        /** Of the blocks each section was last recorded from. */
        final long[] stamps = new long[MAX_SECTIONS];
        volatile int known;
        /** Its chunk left with known ground: the answers still count on that ground. */
        boolean left;

        Column(int x, int z, long stamp) {
            this.x = x;
            this.z = z;
            Arrays.fill(this.stamps, stamp);
        }
    }

    private record World(Object lightEngine, int minSectionY, AtomicReferenceArray<Column> columns, AtomicInteger added, AtomicInteger removed) {
    }

    private record Request(World world, double x, double y, double z, double margin) {
    }

    /** {@code shown}: a bit per section that has to be drawn. */
    private record Answer(World world, double x, double y, double z, double margin, int chunkX, int chunkZ, int[] shown, int removed) {
    }

    /** Blocks that turned solid, or whose chunk just came. They count once their mesh had time to get to the screen: until then it shows what was there before. */
    private record Pending(Column column, int section, long[] cells, long stamp, long due) {
    }

    private static final long PENDING_NANOS = 1_000_000_000L;
    private static final ConcurrentLinkedQueue<Pending> PENDING = new ConcurrentLinkedQueue<>();
    private static final AtomicLong STAMP = new AtomicLong();
    private static volatile @Nullable World world;
    /** The newest answer and the one before it: either will do while the camera is within its margin. */
    private static volatile @Nullable Answer answer, before;
    private static @Nullable ClientLevel level;

    private static final Object LOCK = new Object();
    private static @Nullable Request request;
    private static boolean busy;
    private static @Nullable Thread worker;

    // Render thread.
    private static double askedX, askedY, askedZ, askedMargin, oldX, oldY, oldZ, speedX, speedY, speedZ;
    private static int askedAdded, askedRemoved;
    private static long askedAt, oldAt;
    private static @Nullable Answer current;

    // Numbers for the log.
    private static long statsAt, sections, hiddenSections, faces, hiddenFaces;
    private static int frames, answered, sliceFrames, missInside, missNone, missRemoved, missMoved;
    private static long sliceAt, sliceLast;
    private static boolean sliceActive;
    private static volatile long workNs;
    /** How long an answer takes, on the slow side: up at once, down slowly. */
    private static volatile long slowWorkNs;
    private static volatile int workCount;

    private HiddenTerrain() {
    }

    /** How many meshed sections were recorded, and how many were not because of a missing hook or a mesh of another world. */
    private static final AtomicInteger RECORDED = new AtomicInteger(), REFUSED = new AtomicInteger();

    /** Meshing thread: remembers the solid cells of a section from the same copy of the blocks its mesh is built from. */
    public static void meshing(RenderSectionRegion region, SectionPos pos) {
        World w = world;
        // A mesh of the world that was just left must not mark ground in the new one.
        long stamp = (Object) region instanceof Stamped made ? made.puremetal$stamp() : 0L;
        if (w != null && stamp != 0L && region.getLightEngine() == w.lightEngine) record(w, region, pos, stamp);
        else REFUSED.incrementAndGet();
    }

    /** The same for a mesher whose blocks do not say which world they are of: {@code of} is {@link #enter}'s answer from when the task was made. */
    public static void meshing(@Nullable Object of, BlockGetter blocks, SectionPos pos, long stamp) {
        if (of instanceof World w && w == world) record(w, blocks, pos, stamp);
        else REFUSED.incrementAndGet();
    }

    private static void record(World w, BlockGetter region, SectionPos pos, long stamp) {
        // Without the hooks that say when ground is gone, nothing may count as ground.
        if (!MixinHooks.hiddenChunksReady()) {
            REFUSED.incrementAndGet();
            return;
        }
        RECORDED.incrementAndGet();
        int sy = pos.y() - w.minSectionY;
        if (sy < 0 || sy >= MAX_SECTIONS) return;
        long[] cells = new long[8]; // by layer, bit z * 8 + x
        Arrays.fill(cells, -1L);
        BlockPos.MutableBlockPos at = new BlockPos.MutableBlockPos();
        int x0 = pos.minBlockX(), y0 = pos.minBlockY(), z0 = pos.minBlockZ();
        for (int y = 0; y < 16; y++) {
            for (int z = 0; z < 16; z++) {
                for (int x = 0; x < 16; x++) {
                    long bit = 1L << ((z >> 1) * 8 + (x >> 1));
                    if ((cells[y >> 1] & bit) != 0L && !region.getBlockState(at.set(x0 + x, y0 + y, z0 + z)).isSolidRender()) {
                        cells[y >> 1] &= ~bit;
                    }
                }
            }
        }
        store(w, pos.x(), sy, pos.z(), cells, stamp);
    }

    private static void store(World w, int cx, int sy, int cz, long @Nullable [] cells, long stamp) {
        int slot = Math.floorMod(cz, STORE) * STORE + Math.floorMod(cx, STORE);
        Column column = w.columns.get(slot);
        while (column == null || column.x != cx || column.z != cz) {
            Column fresh = new Column(cx, cz, 0L);
            if (w.columns.compareAndSet(slot, column, fresh)) column = fresh;
            else column = w.columns.get(slot);
        }
        boolean removed = false, changed, later = false;
        synchronized (column) {
            if (stamp < column.stamps[sy]) return; // made before what is known now
            column.stamps[sy] = stamp;
            boolean first = (column.known >>> sy & 1) == 0;
            changed = first;
            int word = sy >> 3, shift = (sy & 7) * 8;
            for (int i = 0; i < 64; i++) {
                long bits = 0L;
                if (cells != null) {
                    for (int y = 0; y < 8; y++) bits |= (cells[y] >>> i & 1L) << y;
                }
                int k = i * WORDS + word;
                long old = column.solid[k], had = old >>> shift & 255L;
                later |= (bits & ~had) != 0L;
                bits &= had;
                changed |= had != bits;
                removed |= (had & ~bits) != 0L;
                column.solid[k] = old & ~(255L << shift) | bits << shift;
            }
            column.known |= 1 << sy;
        }
        if (later) PENDING.add(new Pending(column, sy, cells, stamp, System.nanoTime() + PENDING_NANOS));
        if (changed) (removed ? w.removed : w.added).incrementAndGet();
    }

    /** Counts the solid blocks whose wait is over, unless their section was meshed again since. */
    private static synchronized void settle(World w, long now) {
        Pending p;
        while ((p = PENDING.peek()) != null && now - p.due >= 0L) {
            PENDING.poll();
            int word = p.section >> 3, shift = (p.section & 7) * 8;
            synchronized (p.column) {
                if (p.column.stamps[p.section] != p.stamp) continue;
                for (int i = 0; i < 64; i++) {
                    long bits = 0L;
                    for (int y = 0; y < 8; y++) bits |= (p.cells[y] >>> i & 1L) << y;
                    p.column.solid[i * WORDS + word] |= bits << shift;
                }
            }
            w.added.incrementAndGet();
        }
    }

    /** Render thread, before the draws of a frame are collected. */
    public static void frame(@Nullable ClientLevel now, Vec3 cam) {
        current = null;
        enter(now);
        World w = world;
        if (w == null) return;
        long time = System.nanoTime();
        // A spectator inside a block sees through the ground; the game stops its own culling there too.
        boolean inside = now.getBlockState(BlockPos.containing(cam)).isSolidRender();
        Answer found = step(w, cam, time);
        if (!inside) current = found;
        if (LOG) log(time, inside);
    }

    /** Render thread: what is known about this level, started afresh when it is a new one. */
    public static @Nullable Object enter(@Nullable ClientLevel now) {
        if (now != level) {
            level = now;
            current = null;
            askedAt = 0L;
            PENDING.clear();
            World next = now == null || now.getHeight() > MAX_SECTIONS * 16 ? null
                : new World(now.getLightEngine(), now.getMinY() >> 4, new AtomicReferenceArray<>(STORE * STORE), new AtomicInteger(), new AtomicInteger());
            synchronized (LOCK) {
                world = next;
                answer = before = null;
                if (request != null) {
                    request = null;
                    busy = false; // the worker never saw it, and would leave this set for good
                }
            }
        }
        return world;
    }

    /** Asks for a new answer when it is time to, and returns one that holds for this camera, if any. */
    private static @Nullable Answer step(World w, Vec3 cam, long time) {
        if (time - oldAt > 50_000_000L) {
            double s = 1e9 / (time - oldAt);
            speedX = (cam.x - oldX) * s;
            speedY = (cam.y - oldY) * s;
            speedZ = (cam.z - oldZ) * s;
            oldX = cam.x;
            oldY = cam.y;
            oldZ = cam.z;
            oldAt = time;
        }
        settle(w, time);
        int added = w.added.get(), removed = w.removed.get();
        double took = slowWorkNs * 1e-9, speed = Math.sqrt(speedX * speedX + speedY * speedY + speedZ * speedZ);
        if (speed > 100.0) speed = 0.0; // a teleport, not a flight
        // An answer has to last several times as long as it takes to find, so that a busy processor gets fewer of them. It is used from when it is ready
        // until the next one is: aim at the middle of that stretch and make it hold for all of it.
        double period = Math.max(0.08, 4.0 * took);
        double margin = Math.min(MAX_MARGIN, MIN_MARGIN + speed * (0.5 * period + 0.3 * took + 0.02));
        double lead = speed == 0.0 ? 0.0 : Math.min(took + 0.5 * period, took + (margin - MIN_MARGIN) / speed);
        // Ask again just before the camera leaves the last one, or for a finer one after coming to rest.
        double soon = speed == 0.0 ? 0.0 : 1.3 * took + 0.02;
        boolean moved = distance(cam, askedX - speedX * soon, askedY - speedY * soon, askedZ - speedZ * soon) > askedMargin - BOB - 0.1
            || speed < 0.5 && askedMargin > MIN_MARGIN + 0.2;
        if (askedAt == 0L || moved || removed != askedRemoved || added != askedAdded && time - askedAt > 500_000_000L) {
            synchronized (LOCK) {
                if (!busy) {
                    askedX = cam.x + speedX * lead;
                    askedY = cam.y + speedY * lead;
                    askedZ = cam.z + speedZ * lead;
                    askedMargin = margin;
                    askedAdded = added;
                    askedRemoved = removed;
                    askedAt = time;
                    request = new Request(w, askedX, askedY, askedZ, margin);
                    busy = true;
                    if (worker == null) {
                        worker = new Thread(HiddenTerrain::work, "Pure Metal Hidden Terrain");
                        worker.setDaemon(true);
                        worker.start();
                    }
                    LOCK.notifyAll();
                }
            }
        }
        int now = w.removed.get();
        Answer newest = answer, older = before;
        if (holds(newest, w, cam, now)) return newest;
        if (holds(older, w, cam, now)) return older;
        if (active) {
            if (newest == null) missNone++;
            else if (newest.removed != now) missRemoved++;
            else missMoved++;
        }
        return null;
    }

    private static boolean holds(@Nullable Answer a, World w, Vec3 cam, int removed) {
        return a != null && a.world == w && a.removed == removed && distance(cam, a.x, a.y, a.z) <= a.margin - BOB;
    }

    private static void log(long time, boolean inside) {
        double speed = Math.sqrt(speedX * speedX + speedY * speedY + speedZ * speedZ);
        if (active != sliceActive || time - sliceAt > 2_300_000_000L) {
            if (sliceFrames > 0) {
                LOGGER.info("HIDDEN-TERRAIN slice {} {} fps={}", sliceActive ? "on" : "off", speed > 1.0 ? "moving" : "still",
                    Math.round(sliceFrames * 1e10 / (sliceLast - sliceAt - 400_000_000L)) / 10.0);
            }
            sliceActive = active;
            sliceAt = time;
            sliceFrames = 0;
        } else if (time - sliceAt > 400_000_000L) {
            sliceFrames++;
            sliceLast = time;
        }
        if (active) {
            frames++;
            if (current != null) answered++;
            if (inside) missInside++;
        }
        if (time - statsAt > 2_000_000_000L) {
            if (statsAt != 0L && frames > 0) {
                LOGGER.info("HIDDEN-TERRAIN frames={} withAnswer={}% (inside {} none {} removed {} moved {}) sections/f={} hidden={}% faces/f={} hidden={}% updates={} ms/update={} recorded={} refused={} hooks={}", frames,
                    100L * answered / frames, missInside, missNone, missRemoved, missMoved, sections / frames, 100L * hiddenSections / Math.max(1L, sections), faces / frames,
                    100L * hiddenFaces / Math.max(1L, faces), workCount, workCount == 0 ? 0 : workNs / workCount / 100_000L / 10.0,
                    RECORDED.get(), REFUSED.get(), Integer.toHexString(MixinHooks.bits()));
            }
            statsAt = time;
            sections = hiddenSections = faces = hiddenFaces = 0L;
            frames = answered = missInside = missNone = missRemoved = missMoved = 0;
        }
    }

    private static double distance(Vec3 cam, double x, double y, double z) {
        double dx = cam.x - x, dy = cam.y - y, dz = cam.z - z;
        return Math.sqrt(dx * dx + dy * dy + dz * dz);
    }

    /** Render thread, after {@link #frame}: nothing of this section can be seen. */
    public static boolean hidden(BlockPos origin) {
        return hidden(origin.getX() >> 4, origin.getY() >> 4, origin.getZ() >> 4);
    }

    public static boolean hidden(int sectionX, int sectionY, int sectionZ) {
        Answer a = current;
        if (a == null || !active) return false;
        int x = sectionX - a.chunkX, z = sectionZ - a.chunkZ, y = sectionY - a.world.minSectionY;
        if (x < 0 || z < 0 || x >= GRID || z >= GRID || y < 0 || y >= MAX_SECTIONS) return false;
        return (a.shown[z * GRID + x] >>> y & 1) == 0;
    }

    /** Render thread, after {@link #frame}: another object whenever {@link #hidden} may have changed. Null: nothing is hidden. */
    public static @Nullable Object token() {
        return active ? current : null;
    }

    public static void countSections(int all, int hidden) {
        sections += all;
        hiddenSections += hidden;
    }

    public static void count(int sectionFaces, boolean hidden) {
        sections++;
        faces += sectionFaces;
        if (hidden) {
            hiddenSections++;
            hiddenFaces += sectionFaces;
        }
    }

    /** Render thread: a number for what the blocks look like now. A mesh made from an older copy must not bring back ground that is gone. */
    public static long stamp() {
        // Here too: with some options no frame asks for hidden terrain, and what waits would pile up.
        World w = world;
        if (w != null && !PENDING.isEmpty()) settle(w, System.nanoTime());
        return STAMP.incrementAndGet();
    }

    /** Render thread: a section has only air left. It is never meshed again, so nothing else would say that its ground is gone. */
    public static void emptied(ClientLevel in, int cx, int sectionY, int cz) {
        World w = world;
        if (w == null || in != level) return;
        int sy = sectionY - w.minSectionY;
        if (sy >= 0 && sy < MAX_SECTIONS) store(w, cx, sy, cz, null, stamp());
    }

    /** Render thread: a chunk arrived or left. What was known about it may no longer be so. */
    public static void chunk(ClientLevel in, int cx, int cz, boolean arrived) {
        World w = world;
        if (w == null || in != level) return;
        int slot = Math.floorMod(cz, STORE) * STORE + Math.floorMod(cx, STORE);
        Column old = w.columns.get(slot);
        if (!arrived && old != null && (old.x != cx || old.z != cz)) return; // the place belongs to a chunk nearer to the player by now
        // Stamped, also when nothing was known yet, so that a mesh still being made from the old blocks is not believed either.
        Column fresh = new Column(cx, cz, stamp());
        fresh.left = !arrived && old != null && (old.known != 0 || old.left);
        old = w.columns.getAndSet(slot, fresh);
        if (old == null || old.x != cx || old.z != cz || old.known == 0 && !old.left) return;
        // A chunk that left is mostly far behind the player: a new answer soon is enough. One replaced in place may show what is behind it at once.
        (arrived ? w.removed : w.added).incrementAndGet();
    }

    private static void work() {
        while (true) {
            Request r;
            synchronized (LOCK) {
                busy = request != null;
                while (request == null) {
                    try {
                        LOCK.wait();
                    } catch (InterruptedException e) {
                        return;
                    }
                }
                r = request;
                request = null;
            }
            long start = System.nanoTime();
            try {
                Answer next = find(r);
                synchronized (LOCK) {
                    if (r.world == world) { // else that world was left meanwhile, and nothing may keep it
                        before = answer;
                        answer = next;
                    }
                }
            } catch (Exception e) {
                LOGGER.error("Pure Metal: hidden terrain stopped", e);
                answer = before = null;
                return; // busy stays set: no more requests, everything is drawn
            }
            long took = System.nanoTime() - start;
            slowWorkNs = Math.min(100_000_000L, Math.max(took, slowWorkNs - slowWorkNs / 8));
            workNs += took;
            workCount++;
            r = null; // waiting must not keep a world that was left
        }
    }

    private static double bin(double slope) {
        return (slope / (1.0 + Math.abs(slope)) + 1.0) * (BINS / 2);
    }

    private static int floor(double v) {
        return (int) Math.floor(v);
    }

    private static Answer find(Request r) throws Exception {
        int removed = r.world.removed.get(); // before any cell is read: ground that goes away from here on voids the answer
        int chunkX = floor(r.x / 16) - RADIUS, chunkZ = floor(r.z / 16) - RADIUS;
        Column[] columns = new Column[GRID * GRID];
        int[] known = new int[GRID * GRID];
        for (int z = 0; z < GRID; z++) {
            for (int x = 0; x < GRID; x++) {
                Column c = r.world.columns.get(Math.floorMod(chunkZ + z, STORE) * STORE + Math.floorMod(chunkX + x, STORE));
                if (c != null && c.x == chunkX + x && c.z == chunkZ + z) {
                    columns[z * GRID + x] = c;
                    known[z * GRID + x] = c.known;
                }
            }
        }
        List<Future<int[]>> parts = new ArrayList<>();
        for (int i = 1; i < THREADS; i++) {
            int first = i;
            parts.add(Tools.HELPERS.submit(() -> search(r, columns, known, chunkX, chunkZ, first)));
        }
        int[] seen = search(r, columns, known, chunkX, chunkZ, 0);
        for (Future<int[]> part : parts) {
            int[] more = part.get();
            for (int s = 0; s < seen.length; s++) seen[s] |= more[s];
        }
        for (int s = 0; s < seen.length; s++) {
            // The search ends at REACH. A section that is not wholly inside it was not looked at properly.
            double x = Math.abs(s % GRID * 16 + 8 - (r.x - chunkX * 16.0)) + 8, z = Math.abs(s / GRID * 16 + 8 - (r.z - chunkZ * 16.0)) + 8;
            seen[s] |= x * x + z * z > (double) REACH * REACH ? -1 : ~known[s];
        }
        return new Answer(r.world, r.x, r.y, r.z, r.margin, chunkX, chunkZ, seen, removed);
    }

    /** Every {@link #THREADS}th wedge: the sections a sight line reaches. */
    private static int[] search(Request r, Column[] columns, int[] known, int chunkX, int chunkZ, int first) {
        int[] seen = new int[GRID * GRID];
        double camX = r.x - chunkX * 16.0, camY = r.y - r.world.minSectionY * 16.0, camZ = r.z - chunkZ * 16.0;
        double widen = 1.0 / Math.cos(Math.PI / WEDGES);
        double[] COS = Tools.COS, SIN = Tools.SIN;
        long[] open = new long[BIN_WORDS];
        for (int i = first; i < WEDGES; i += THREADS) {
            Arrays.fill(open, -1L);
            double loC = Math.min(COS[i], COS[i + 1]), hiC = Math.max(COS[i], COS[i + 1]);
            double loS = Math.min(SIN[i], SIN[i + 1]), hiS = Math.max(SIN[i], SIN[i + 1]);
            for (int r0 = 0; r0 < REACH; r0 += CELL) {
                int r1 = r0 + CELL;
                double outer = r1 * widen, inv0 = 1.0 / Math.max(r0, 1e-3), inv1 = 1.0 / r1;
                // Box around this piece of the ring. The axes are wedge edges, so a wedge never leaves its quadrant.
                double left = camX + (loC < -1e-9 ? loC * outer : loC * r0), right = camX + (hiC > 1e-9 ? hiC * outer : hiC * r0);
                double back = camZ + (loS < -1e-9 ? loS * outer : loS * r0), front = camZ + (hiS > 1e-9 ? hiS * outer : hiS * r0);
                int sx0 = Math.max(0, floor((left - OVERHANG) / 16)), sx1 = Math.min(GRID - 1, floor((right + OVERHANG) / 16));
                int sz0 = Math.max(0, floor((back - OVERHANG) / 16)), sz1 = Math.min(GRID - 1, floor((front + OVERHANG) / 16));
                if (sx0 > sx1 || sz0 > sz1) break;
                // Sections first: a sight line gets to the front of a section before this ring can stop it.
                for (int sz = sz0; sz <= sz1; sz++) {
                    for (int sx = sx0; sx <= sx1; sx++) {
                        int s = sz * GRID + sx, todo = known[s] & ~seen[s];
                        while (todo != 0) {
                            int y = Integer.numberOfTrailingZeros(todo);
                            todo &= todo - 1;
                            double lo = y * 16 - camY - OVERHANG, hi = lo + 16 + 2 * OVERHANG;
                            if (any(open, floor(bin(lo * (lo < 0 ? inv0 : inv1)) - 1e-6), floor(bin(hi * (hi > 0 ? inv0 : inv1)) + 1e-6) + 1)) {
                                seen[s] |= 1 << y;
                            }
                        }
                    }
                }
                int x0 = floor((left - r.margin) / CELL - 1e-6), x1 = floor((right + r.margin) / CELL + 1e-6);
                int z0 = floor((back - r.margin) / CELL - 1e-6), z1 = floor((front + r.margin) / CELL + 1e-6);
                if (x0 < 0 || z0 < 0 || x1 >= GRID_CELLS || z1 >= GRID_CELLS) continue;
                long a = -1L, b = -1L, c = -1L;
                for (int z = z0; z <= z1 && (a | b | c) != 0L; z++) {
                    for (int x = x0; x <= x1; x++) {
                        Column column = columns[(z >> 3) * GRID + (x >> 3)];
                        if (column == null) {
                            a = b = c = 0L;
                            break;
                        }
                        int k = ((z & 7) * 8 + (x & 7)) * WORDS;
                        a &= column.solid[k];
                        b &= column.solid[k + 1];
                        c &= column.solid[k + 2];
                    }
                }
                if ((a | b | c) == 0L) continue;
                // Runs of solid cells: a sight line whose height is inside one anywhere in this ring has met the ground.
                for (int at = next(a, b, c, 0); at < LEVELS;) {
                    int top = next(~a, ~b, ~c, at);
                    double lo = at * CELL + r.margin - camY, hi = top * CELL - r.margin - camY;
                    at = next(a, b, c, top);
                    if (lo < hi) {
                        close(open, (int) Math.ceil(bin(lo * (lo < 0 ? inv0 : inv1)) + 1e-6), floor(bin(hi * (hi > 0 ? inv0 : inv1)) - 1e-6));
                    }
                }
                long rest = 0L;
                for (long o : open) rest |= o;
                if (rest == 0L) break;
            }
        }
        return seen;
    }

    /** First set bit from {@code i} on, or {@link #LEVELS}. */
    private static int next(long a, long b, long c, int i) {
        if (i < 64) {
            long v = a & -1L << i;
            if (v != 0L) return Long.numberOfTrailingZeros(v);
            i = 64;
        }
        if (i < 128) {
            long v = b & -1L << i; // shifts use the low 6 bits
            if (v != 0L) return 64 + Long.numberOfTrailingZeros(v);
            i = 128;
        }
        if (i < LEVELS) {
            long v = c & -1L << i;
            if (v != 0L) return 128 + Long.numberOfTrailingZeros(v);
        }
        return LEVELS;
    }

    private static boolean any(long[] m, int from, int to) {
        from = Math.max(from, 0);
        to = Math.min(to, BINS);
        if (from >= to) return false;
        int i = from >> 6, j = to - 1 >> 6;
        long first = -1L << from, last = -1L >>> 63 - (to - 1 & 63);
        if (i == j) return (m[i] & first & last) != 0L;
        if ((m[i] & first) != 0L) return true;
        for (int k = i + 1; k < j; k++) {
            if (m[k] != 0L) return true;
        }
        return (m[j] & last) != 0L;
    }

    private static void close(long[] m, int from, int to) {
        from = Math.max(from, 0);
        to = Math.min(to, BINS);
        if (from >= to) return;
        int i = from >> 6, j = to - 1 >> 6;
        long first = -1L << from, last = -1L >>> 63 - (to - 1 & 63);
        if (i == j) {
            m[i] &= ~(first & last);
            return;
        }
        m[i] &= ~first;
        for (int k = i + 1; k < j; k++) m[k] = 0L;
        m[j] &= ~last;
    }
}

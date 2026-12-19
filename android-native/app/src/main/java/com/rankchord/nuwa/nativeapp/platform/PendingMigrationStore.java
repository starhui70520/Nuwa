package com.rankchord.nuwa.nativeapp.platform;

import android.content.Context;
import android.content.SharedPreferences;

import java.io.BufferedInputStream;
import java.io.Closeable;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.Base64;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import java.util.function.LongSupplier;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

/**
 * 模块职责：DeepSeek 历史一键迁移导出包的崩溃安全暂存、双通道（HTTP 断点续传 / Blob Base64 分片）预算受控写入、流式 ZIP/ZIP64 中央目录与 CRC32 双重完整性核验及原子重命名发布仓。
 * 调用链与依赖：被 {@link MigrationWebViewActivity}、{@link MigrationTransfer} 以及主应用导入协调器（{@link #current} / {@link #acknowledge}）在 IO 线程调用，依赖 {@link MigrationPolicy}。
 * 核心约束：
 * 1. **文件系统为唯一权威源**：导出包经 `fd.sync()`、完整 ZIP/ZIP64 中央目录 + 本地头偏移 + 流式解压 CRC32 + 至少含一个合法 JSON 历史候选条目核验通过后，通过 `ATOMIC_MOVE` 命名为 19 位单调序号前缀的不可变 `.zip` 文件并执行目录 `fsync`；SharedPreferences 仅作兼容镜像，绝不信任或删除偏好中记录的任意外部路径。
 * 2. **防并发误清扫与防跨号误导**：进程级同步集 `ACTIVE` 保护正在写入的 `.part` 暂存文件不被目录清扫误删；{@link #current(Context, String)} 严格要求调用方传入的回传路径与当前最新已发布文件完全一致，防止陈旧 Activity 结果意外导入另一账号的更新导出包。
 * 3. **防 ZIP 炸弹与防截断**：单纯 `ZipInputStream` 会放过缺失中央目录的截断包，而 `ZipFile` 在部分 Android 版本上会一次性将百万文件名载入内存；{@link #verifyZip} 先定位尾部 EOCD/ZIP64 EOCD，再双流同步比对中央目录与本地流并限制解压后累计总字节不超过 8 GiB（`MigrationPolicy.MAX_BYTES`）。
 */
public final class PendingMigrationStore {
    static final String PREFS_NAME = "dsapp_migration";
    static final String KEY_PENDING_PATH = "pending_path";
    static final String KEY_PENDING_NAME = "pending_name";
    static final String DEFAULT_NAME = "deepseek_data.zip";
    static final int BLOB_BYTES = MigrationPolicy.CHUNK_BYTES;
    private static final Pattern PUBLISHED = Pattern.compile("[0-9]{19}-[a-f0-9-]{36}\\.zip");
    private static final Pattern STAGING = Pattern.compile("download-[0-9]+\\.part");
    private static final Pattern RANGE = Pattern.compile("bytes ([0-9]+)-([0-9]+)/([0-9]+)", Pattern.CASE_INSENSITIVE);
    // The activity and importer run in the same app process. Never sweep a live transfer.
    private static final Set<File> ACTIVE = new HashSet<>();

    private final File directory;
    private final File legacy;
    private final Consumer<File> mirror;
    private final LongSupplier usableSpace;

    PendingMigrationStore(File filesDir, Consumer<File> mirror) {
        this(filesDir, mirror, filesDir::getUsableSpace);
    }

    PendingMigrationStore(File filesDir, Consumer<File> mirror, LongSupplier usableSpace) {
        directory = new File(filesDir, "pending_migrations");
        legacy = new File(filesDir, "pending_migration.zip");
        this.mirror = mirror;
        this.usableSpace = usableSpace;
    }

    static PendingMigrationStore open(Context context) {
        return new PendingMigrationStore(context.getFilesDir(), file -> {
            SharedPreferences.Editor edit = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit();
            if (file == null) {
                edit.remove(KEY_PENDING_PATH).remove(KEY_PENDING_NAME);
            } else {
                edit.putString(KEY_PENDING_PATH, file.getAbsolutePath()).putString(KEY_PENDING_NAME, DEFAULT_NAME);
            }
            edit.commit();
        });
    }

    /** 获取当前待导入的权威迁移包文件；若指定了 {@code returnedPath} 但与最新已发布包不符，则返回 {@code null} 拒绝错位导入。 */
    public static File current(Context context, String returnedPath) throws IOException {
        return open(context).current(returnedPath);
    }

    /** 在历史归档成功导入主数据库后核销并物理删除指定的已发布迁移包文件。 */
    public static boolean acknowledge(Context context, File file) throws IOException {
        return open(context).acknowledge(file);
    }

    File current(String returnedPath) throws IOException {
        synchronized (ACTIVE) {
            File file = latest();
            if (file == null || (returnedPath != null && !file.getAbsolutePath().equals(returnedPath))) {
                return null;
            }
            return file;
        }
    }

    boolean acknowledge(File file) throws IOException {
        synchronized (ACTIVE) {
            if (file == null || !file.equals(latest())) return false;
            Files.delete(file.toPath());
            syncDirectory(file.getParentFile());
            updateMirror(latest());
            return true;
        }
    }

    private File latest() throws IOException {
        File latest = null;
        if (directory.exists()) {
            try (DirectoryStream<Path> children = Files.newDirectoryStream(directory.toPath())) {
                for (Path path : children) {
                    File file = path.toFile();
                    String name = file.getName();
                    if (PUBLISHED.matcher(name).matches() && Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) {
                        if (latest == null || name.compareTo(latest.getName()) > 0) latest = file;
                    } else if (STAGING.matcher(name).matches() && !ACTIVE.contains(file)) {
                        // A crash can leave a partial transfer. Never touch unrelated files or old archives.
                        file.delete();
                    }
                }
            }
        }
        // Older builds cleared pending_path *before* import. Also recover that known location
        // without a marker, but never open or delete an arbitrary path supplied by preferences.
        if (latest == null && Files.isRegularFile(legacy.toPath(), LinkOption.NOFOLLOW_LINKS)) return legacy;
        return latest;
    }

    private void updateMirror(File file) {
        try {
            mirror.accept(file);
        } catch (RuntimeException ignored) {
            // A preference failure cannot roll back (or trigger a repeat of) a committed rename.
        }
    }

    private static void syncDirectory(File dir) {
        try (FileChannel channel = FileChannel.open(dir.toPath())) {
            channel.force(true);
        } catch (IOException | UnsupportedOperationException ignored) {
            // Some filesystems don't expose directory fsync. The file itself was synced before rename.
        }
    }

    /** 开启一个新的受 `ACTIVE` 保护且已完成初始磁盘剩余空间预算核验的 `.part` 暂存下载句柄。 */
    Download begin() throws IOException {
        synchronized (ACTIVE) {
            if (!directory.isDirectory()) {
                Files.createDirectories(directory.toPath());
                syncDirectory(directory.getParentFile());
            }
            File file = File.createTempFile("download-", ".part", directory);
            try {
                Download download = new Download(file);
                ACTIVE.add(file);
                return download;
            } catch (IOException e) {
                file.delete();
                throw e;
            }
        }
    }

    private File publish(File part, BooleanSupplier active) throws IOException {
        synchronized (ACTIVE) {
            File latest = latest();
            long sequence = latest == null || latest.equals(legacy) ? 1L
                : Math.addExact(1L, Long.parseLong(latest.getName().substring(0, 19)));
            String name = String.format(Locale.ROOT, "%019d-%s.zip", sequence, UUID.randomUUID());
            File file = new File(directory, name);
            checkActive();
            if (!active.getAsBoolean()) throw new InterruptedIOException();
            Files.move(part.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE);
            syncDirectory(directory);
            updateMirror(file);
            return file;
        }
    }

    static void checkActive() throws InterruptedIOException {
        if (Thread.currentThread().isInterrupted()) throw new InterruptedIOException();
    }

    private static int u16(ByteBuffer b, int at) { return b.getShort(at) & 0xffff; }
    private static long u32(ByteBuffer b, int at) { return b.getInt(at) & 0xffffffffL; }

    private static void requireZip(boolean valid) throws IOException {
        if (!valid) throw new IOException("Incomplete or invalid migration archive");
    }

    private static boolean historyCandidate(String path) {
        String name = path.substring(path.lastIndexOf('/') + 1);
        return name.endsWith(".json") && !name.equals("manifest.json") && !name.equals("chat_session_index.json")
            && !name.startsWith("yejian") && !path.contains("_files/") && !path.contains("__MACOSX");
    }

    // A ZIP containing only metadata or an HTML error page isn't a migration. The importer
    // owns full JSON/schema validation, including support for renamed legacy JSON payloads.
    private static int firstToken(byte[] data, int length) {
        for (int i = 0; i < length; i++) {
            int b = data[i] & 0xff;
            if (b == 0xef || b == 0xbb || b == 0xbf || b == ' ' || b == '\t' || b == '\n' || b == '\r') continue;
            return b;
        }
        return -1;
    }

    // When a 32-bit field is saturated, the real value must be present in extra tag 0x0001,
    // in this order. In particular an offset alone becomes ZIP64 after the first 4 GiB.
    private static void readSizesAndOffset(ByteBuffer header, ByteBuffer extra, long[] values) throws IOException {
        values[0] = u32(header, 24);
        values[1] = u32(header, 20);
        values[2] = u32(header, 42);
        if (values[0] != 0xffffffffL && values[1] != 0xffffffffL && values[2] != 0xffffffffL) return;
        int end = u16(header, 30);
        for (int field = 0; field <= end - 4; ) {
            int next = field + 4 + u16(extra, field + 2);
            requireZip(next <= end);
            if (u16(extra, field) == 1) {
                int position = field + 4;
                for (int i = 0; i < values.length; i++) {
                    if (values[i] != 0xffffffffL) continue;
                    requireZip(position <= next - 8);
                    values[i] = extra.getLong(position);
                    requireZip(values[i] >= 0);
                    position += 8;
                }
                return;
            }
            field = next;
        }
        throw new IOException("Missing ZIP64 entry fields");
    }

    private static void checkOffset(long gap, boolean descriptor) throws IOException {
        // A data descriptor stores CRC plus two sizes, optionally prefixed by its signature.
        requireZip(descriptor ? (gap == 12 || gap == 16 || gap == 20 || gap == 24) : gap == 0);
    }

    /**
     * 双流同步校验 ZIP / ZIP64 归档完整性：核对尾部 EOCD、中央目录与本地头一致性、无加密标志、解压累计体积上限、每项 CRC32 以及至少存在一份合法 JSON 历史数据。
     */
    private static void verifyZip(File file) throws IOException {
        long count, start, size;
        try (RandomAccessFile input = new RandomAccessFile(file, "r")) {
            long length = input.length();
            int capacity = (int) Math.min(length, 20 + 22 + 0xffff);
            ByteBuffer tail = ByteBuffer.allocate(capacity).order(ByteOrder.LITTLE_ENDIAN);
            input.seek(length - capacity);
            input.readFully(tail.array());
            int end = capacity - 22;
            while (end >= 0 && (tail.getInt(end) != 0x06054b50 || end + 22 + u16(tail, end + 20) != capacity)) {
                end--;
            }
            requireZip(end >= 0 && tail.getInt(end + 4) == 0 && u16(tail, end + 8) == u16(tail, end + 10));
            long directoryEnd = length - capacity + end;
            count = u16(tail, end + 10);
            size = u32(tail, end + 12);
            start = u32(tail, end + 16);
            if (end >= 20 && tail.getInt(end - 20) == 0x07064b50) {
                long position = tail.getLong(end - 12);
                requireZip(tail.getInt(end - 16) == 0 && tail.getInt(end - 4) == 1
                    && position >= 0 && position <= directoryEnd - 76);
                input.seek(position);
                ByteBuffer zip64 = ByteBuffer.allocate(56).order(ByteOrder.LITTLE_ENDIAN);
                input.readFully(zip64.array());
                requireZip(zip64.getInt(0) == 0x06064b50 && zip64.getLong(4) == directoryEnd - 32 - position
                    && zip64.getLong(16) == 0 && zip64.getLong(24) == zip64.getLong(32));
                requireZip((count == 0xffff || count == zip64.getLong(32))
                    && (size == 0xffffffffL || size == zip64.getLong(40))
                    && (start == 0xffffffffL || start == zip64.getLong(48)));
                count = zip64.getLong(32);
                size = zip64.getLong(40);
                start = zip64.getLong(48);
                directoryEnd = position;
            }
            requireZip(start >= 30 && size == directoryEnd - start && count > 0 && count <= size / 46);
        }

        try (FileInputStream central = new FileInputStream(file);
             ZipInputStream local = new ZipInputStream(new BufferedInputStream(new FileInputStream(file), 65536))) {
            central.getChannel().position(start);
            DataInputStream entries = new DataInputStream(new BufferedInputStream(central, 65536));
            ByteBuffer header = ByteBuffer.allocate(46).order(ByteOrder.LITTLE_ENDIAN);
            byte[] scratch = new byte[65536];
            ByteBuffer fields = ByteBuffer.wrap(scratch).order(ByteOrder.LITTLE_ENDIAN);
            long[] values = new long[3];
            long payloadEnd = 0;
            long expandedTotal = 0;
            boolean descriptor = false;
            boolean history = false;
            for (long i = 0; i < count; i++) {
                checkActive();
                entries.readFully(header.array());
                int name = u16(header, 28);
                int extra = u16(header, 30);
                int comment = u16(header, 32);
                size -= 46L + name + extra + comment;
                requireZip(size >= 0 && header.getInt(0) == 0x02014b50 && name > 0
                    && (u16(header, 8) & 1) == 0 && u16(header, 34) == 0);
                ZipEntry entry = local.getNextEntry();
                entries.readFully(scratch, 0, name);
                requireZip(entry != null && entry.getMethod() == u16(header, 10)
                    && entry.getName().equals(new String(scratch, 0, name, StandardCharsets.UTF_8)));
                entries.readFully(scratch, 0, extra);
                readSizesAndOffset(header, fields, values);
                requireZip(values[0] >= 0 && values[0] <= MigrationPolicy.MAX_BYTES - expandedTotal);
                expandedTotal += values[0];
                checkOffset(values[2] - payloadEnd, descriptor);
                descriptor = (u16(header, 8) & 8) != 0;
                byte[] localExtra = entry.getExtra();
                long body = values[2] + 30L + name + (localExtra == null ? 0 : localExtra.length);
                requireZip(body > values[2] && values[1] <= start - body);
                payloadEnd = body + values[1];
                entries.readFully(scratch, 0, comment);
                boolean candidate = !history && historyCandidate(entry.getName());
                long expanded = 0;
                int read;
                while ((read = local.read(scratch)) != -1) {
                    checkActive();
                    requireZip(read > 0 && read <= values[0] - expanded);
                    expanded += read;
                    if (candidate) {
                        int token = firstToken(scratch, read);
                        history = token == '[' || token == '{';
                        candidate = token < 0;
                    }
                }
                requireZip(entry.getCrc() == u32(header, 16)
                    && entry.getCompressedSize() == values[1] && entry.getSize() == values[0]);
            }
            checkOffset(start - payloadEnd, descriptor);
            requireZip(history && size == 0 && local.getNextEntry() == null);
        }
    }

    /** 单次导出传输独占的 `.part` 暂存写入会话；一旦写入或长度校验失败即锁定 `failed = true`，禁止残缺数据继续追加或发布。 */
    final class Download implements Closeable {
        private final File part;
        private FileOutputStream out;
        private long size;
        private boolean failed;
        private String validator;
        private long httpLength = -1;
        private long blobLength = -1;
        private final long budget;
        private long nextSpaceCheck;

        private Download(File part) throws IOException {
            this.part = part;
            budget = MigrationPolicy.budget(usableSpace.getAsLong());
            if (budget < 22) throw new IOException("Insufficient migration space");
            out = new FileOutputStream(part);
        }

        long size() { return size; }

        boolean failed() { return failed; }

        private void restart() throws IOException {
            requireWritable();
            failed = true;
            out.getChannel().truncate(0).position(0);
            size = 0;
            validator = null;
            httpLength = -1;
            nextSpaceCheck = 0;
            failed = false;
        }

        String ifRange() {
            return size > 0 && size != httpLength ? validator : null;
        }

        /** Only append a contiguous final range of the same strong ETag. Otherwise retry from zero. */
        long httpResponse(int code, long length, String range, String tag) throws IOException {
            requireWritable();
            if (length < -1 || length > budget) failSize();
            if (code == 200) {
                if (length != -1 && !MigrationPolicy.validSize(length)) failSize();
                if (size > 0) restart();
                validator = tag != null && tag.length() > 1 && tag.startsWith("\"") && tag.endsWith("\"")
                    ? tag : null;
                httpLength = length;
                return length;
            }
            if (code == 206 && ifRange() != null && validator.equals(tag) && range != null) {
                Matcher match = RANGE.matcher(range);
                if (match.matches()) {
                    try {
                        long start = Long.parseLong(match.group(1));
                        long end = Long.parseLong(match.group(2));
                        long total = Long.parseLong(match.group(3));
                        if (total > budget) failSize();
                        if (start == size && total > size && end == total - 1
                            && (httpLength < 0 || httpLength == total) && (length < 0 || length == total - size)) {
                            httpLength = total;
                            return total;
                        }
                    } catch (NumberFormatException ignored) {
                        // Reject overflow just like a mismatched range.
                    }
                }
            }
            if (code == 206 || code == 416) restart();
            throw new IOException("Unexpected HTTP response");
        }

        private void requireWritable() throws IOException {
            checkActive();
            if (failed || out == null) throw new IOException("Transfer closed");
        }

        private void failSize() throws IOException {
            failed = true;
            throw new IOException("Migration transfer exceeds the available budget");
        }

        void beginBlob(long total) throws IOException {
            requireWritable();
            if (!MigrationPolicy.validSize(total) || total > budget || blobLength != -1 || size > 0) failSize();
            blobLength = total;
        }

        void write(byte[] bytes, int length, long expected) throws IOException {
            requireWritable();
            failed = true;
            if (length <= 0 || length > bytes.length || expected < -1 || expected > budget ||
                size > budget - length || (expected >= 0 && size > expected - length)) {
                throw new IOException("Unexpected transfer length");
            }
            if (size >= nextSpaceCheck) {
                if (MigrationPolicy.budget(usableSpace.getAsLong()) < length) failSize();
                nextSpaceCheck = size + 4L * 1024 * 1024;
            }
            out.write(bytes, 0, length);
            size += length;
            failed = false;
        }

        void writeBlob(String encoded, long loaded, long total) throws IOException {
            requireWritable();
            if (blobLength == -1) beginBlob(total);
            failed = true;
            if (encoded == null || blobLength != total || !MigrationPolicy.acceptsChunk(size, loaded, total, encoded.length())) {
                throw new IOException("Invalid blob chunk");
            }
            byte[] bytes;
            try {
                bytes = Base64.getDecoder().decode(encoded);
            } catch (IllegalArgumentException e) {
                throw new IOException("Invalid blob encoding");
            }
            if (bytes.length > BLOB_BYTES || loaded != size + bytes.length) {
                throw new IOException("Invalid blob offset");
            }
            failed = false;
            write(bytes, bytes.length, total);
        }

        File publish(long expected) throws IOException {
            return publish(expected, () -> true);
        }

        File publish(long expected, BooleanSupplier active) throws IOException {
            requireWritable();
            failed = true;
            if (!active.getAsBoolean()) throw new InterruptedIOException();
            if (!MigrationPolicy.validSize(size) || (blobLength >= 0 && blobLength != size) ||
                (expected >= 0 && expected != size) || part.length() != size) {
                throw new IOException("Incomplete transfer");
            }
            out.getFD().sync();
            out.close();
            out = null;
            verifyZip(part);
            return PendingMigrationStore.this.publish(part, active);
        }

        @Override public void close() throws IOException {
            try {
                if (out != null) out.close();
            } finally {
                out = null;
                synchronized (ACTIVE) {
                    ACTIVE.remove(part);
                    Files.deleteIfExists(part.toPath());
                }
            }
        }
    }
}

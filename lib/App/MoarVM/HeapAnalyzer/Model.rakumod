unit class App::MoarVM::HeapAnalyzer::Model;

use nqp;

# We resolve the top-level data structures asynchronously.
has $!strings-promise;
has $!types-promise;
has $!static-frames-promise;

# Raw, unparsed, snapshot data.
has @!unparsed-snapshots;

# Promises that resolve to parsed snapshots.
has @!snapshot-promises;

has int $!version;

# Holds and provides access to the types data set.
my class Types {
    has int @!repr-name-indexes;
    has int @!type-name-indexes;
    has @!strings;

    submethod BUILD(:@repr-name-indexes, int :@type-name-indexes, :@strings) {
        @!repr-name-indexes := @repr-name-indexes;
        @!type-name-indexes := @type-name-indexes;
        @!strings := @strings;
    }

    method repr-name(int $idx) {
        @!strings[@!repr-name-indexes[$idx]]
    }

    method type-name(int $idx) {
        @!strings[@!type-name-indexes[$idx]]
    }

    method all-with-type($name) {
        my int @found;
        with @!strings.first($name, :k) -> int $goal {
            my int $num-types = @!type-name-indexes.elems;
            loop (my int $i = 0; $i < $num-types; $i++) {
                @found.push($i) if @!type-name-indexes[$i] == $goal;
            }
        }
        @found
    }

    method all-with-repr($name) {
        my int @found;
        with @!strings.first($name, :k) -> int $goal {
            my int $num-types = @!repr-name-indexes.elems;
            loop (my int $i = 0; $i < $num-types; $i++) {
                @found.push($i) if @!repr-name-indexes[$i] == $goal;
            }
        }
        @found
    }
}

# Holds and provides access to the static frames data set.
my class StaticFrames {
    has int @!name-indexes;
    has int @!cuid-indexes;
    has int32 @!lines;
    has int @!file-indexes;
    has @!strings;

    submethod BUILD(:@name-indexes, :@cuid-indexes, :@lines, :@file-indexes, :@strings) {
        @!name-indexes := @name-indexes;
        @!cuid-indexes := @cuid-indexes;
        @!lines := @lines;
        @!file-indexes := @file-indexes;
        @!strings := @strings;
    }

    method summary(int $index) {
        my $name = @!strings[@!name-indexes[$index]] || '<anon>';
        my $line = @!lines[$index];
        my $path = @!strings[@!file-indexes[$index]];
        my $file = $path.split(/<[\\/]>/).tail;
        "$name ($file:$line)"
    }

    method all-with-name($name) {
        my int @found;
        with @!strings.first($name, :k) -> int $goal {
            my int $num-sf = @!name-indexes.elems;
            loop (my int $i = 0; $i < $num-sf; $i++) {
                @found.push($i) if @!name-indexes[$i] == $goal;
            }
        }
        @found
    }
}

# The various kinds of collectable.
my enum CollectableKind is export <<
    :Object(1) TypeObject STable Frame PermRoots InstanceRoots
    CStackRoots ThreadRoots Root InterGenerationalRoots CallStackRoots
>>;

my enum RefKind is export << :Unknown(0) Index String >>;

# Holds data about a snapshot and provides various query operations on it.
my class Snapshot {
    has int8 @!col-kinds;
    has int @!col-desc-indexes;
    has int16 @!col-size;
    has int @!col-unmanaged-size;
    has int @!col-refs-start;
    has int32 @!col-num-refs;

    has @!strings;
    has $!types;
    has $!static-frames;

    has $.num-objects;
    has $.num-type-objects;
    has $.num-stables;
    has $.num-frames;
    has $.total-size;

    has int8 @!ref-kinds;
    has int @!ref-indexes;
    has int @!ref-tos;

    has @!bfs-distances;
    has @!bfs-preds;
    has @!bfs-pred-refs;

    submethod BUILD(
        :@col-kinds, :@col-desc-indexes, :@col-size, :@col-unmanaged-size,
        :@col-refs-start, :@col-num-refs, :@strings, :$!types, :$!static-frames,
        :$!num-objects, :$!num-type-objects, :$!num-stables, :$!num-frames,
        :$!total-size, :@ref-kinds, :@ref-indexes, :@ref-tos
    ) {
        @!col-kinds := @col-kinds;
        @!col-desc-indexes := @col-desc-indexes;
        @!col-size := @col-size;
        @!col-unmanaged-size := @col-unmanaged-size;
        @!col-refs-start := @col-refs-start;
        @!col-num-refs := @col-num-refs;
        @!strings := @strings;
        @!ref-kinds := @ref-kinds;
        @!ref-indexes := @ref-indexes;
        @!ref-tos := @ref-tos;
    }

    method num-references() {
        @!ref-kinds.elems
    }

    method top-by-count(int $n, int $kind) {
        my %top;
        my int $num-cols = @!col-kinds.elems;
        loop (my int $i = 0; $i < $num-cols; $i++) {
            if @!col-kinds[$i] == $kind {
                %top{@!col-desc-indexes[$i]}++;
            }
        }
        self!munge-top-results(%top, $n, $kind)
    }

    method top-by-size(int $n, int $kind) {
        my %top;
        my int $num-cols = @!col-kinds.elems;
        loop (my int $i = 0; $i < $num-cols; $i++) {
            if @!col-kinds[$i] == $kind {
                %top{@!col-desc-indexes[$i]} += @!col-size[$i] + @!col-unmanaged-size[$i];
            }
        }
        self!munge-top-results(%top, $n, $kind)
    }
    
    method !munge-top-results(%top, int $n, int $kind) {
        my @raw-results = %top.sort(-*.value).head($n);
        if $kind == CollectableKind::Frame {
            @raw-results.map({
                [$!static-frames.summary(.key.Int), .value]
            })
        }
        else {
            @raw-results.map({
                [$!types.type-name(.key.Int), .value]
            })
        }
    }

    method find(int $n, int $kind, $cond, $value) {
        my int8 @matching;
        given $cond {
            when 'type' {
                @matching[$_] = 1 for $!types.all-with-type($value);
            }
            when 'repr' {
                @matching[$_] = 1 for $!types.all-with-repr($value);
            }
            when 'name' {
                @matching[$_] = 1 for $!static-frames.all-with-name($value);
            }
            default {
                die "Sorry, don't understand search condition $cond";
            }
        }

        my @results;
        my int $num-cols = @!col-kinds.elems;
        loop (my int $i = 0; $i < $num-cols; $i++) {
            if @!col-kinds[$i] == $kind && @matching[@!col-desc-indexes[$i]] {
                @results.push: [
                    $i,
                    $kind == CollectableKind::Frame
                        ?? $!static-frames.summary(@!col-desc-indexes[$i])
                        !! $!types.type-name(@!col-desc-indexes[$i])
                ];
                last if @results == $n;
            }
        }
        @results
    }

    method describe-col($cur-col) {
        unless $cur-col ~~ ^@!col-kinds.elems {
            die "No such collectable index $cur-col";
        }
        given @!col-kinds[$cur-col] {
            when Object {
                $!types.type-name(@!col-desc-indexes[$cur-col]) ~ ' (Object)'
            }
            when TypeObject {
                $!types.type-name(@!col-desc-indexes[$cur-col]) ~ ' (Type Object)'
            }
            when STable {
                $!types.type-name(@!col-desc-indexes[$cur-col]) ~ ' (STable)'
            }
            when Frame {
                $!static-frames.summary(@!col-desc-indexes[$cur-col]) ~ ' (Frame)'
            }
            when PermRoots { 'Permanent roots' }
            when InstanceRoots { 'VM Instance Roots' }
            when CStackRoots { 'C Stack Roots' }
            when ThreadRoots { 'Thread Roots' }
            when Root { 'Root' }
            when InterGenerationalRoots { 'Inter-generational Roots' }
            when CallStackRoots { 'Call Stack Roots' }
            default { '???' }
        }
    }

    method path($idx) {
        unless $idx ~~ ^@!col-kinds.elems {
            die "No such collectable index $idx";
        }
        self!ensure-bfs();

        my @path;
        my int $cur-col = $idx;
        until $cur-col == -1 {
            @path.unshift: self.describe-col($cur-col) ~ " ($cur-col)";

            my int $pred-ref = @!bfs-pred-refs[$cur-col];
            if $pred-ref >= 0 {
                @path.unshift: do given @!ref-kinds[$pred-ref] {
                    when String {
                        @!strings[@!ref-indexes[$pred-ref]]
                    }
                    when Index {
                        "Index @!ref-indexes[$pred-ref]"
                    }
                    default { 'Unknown' }
                }
            }

            $cur-col = @!bfs-preds[$cur-col];
        }

        @path
    }

    method details($idx) {
        unless $idx ~~ ^@!col-kinds.elems {
            die "No such collectable index $idx";
        }
        my @parts;

        @parts.push: self.describe-col($idx);

        my int $num-refs = @!col-num-refs[$idx];
        my int $refs-start = @!col-refs-start[$idx];
        loop (my int $i = 0; $i < $num-refs; $i++) {
            my int $ref-idx = $refs-start + $i;
            my int $to = @!ref-tos[$ref-idx];

            @parts.push: do given @!ref-kinds[$ref-idx] {
                when String {
                    @!strings[@!ref-indexes[$ref-idx]]
                }
                when Index {
                    "Index @!ref-indexes[$ref-idx]"
                }
                default { 'Unknown' }
            }
            @parts.push: self.describe-col($to) ~ " ($to)";
        }
        @parts;
    }

    method !ensure-bfs() {
        return if @!bfs-distances;

        my int32 @distances;
        my int @pred;
        my int @pred-ref;
        my int8 @color; # 0 = white, 1 = grey, 2 = black

        @color[0] = 1;
        @distances[0] = 0;
        @pred[0] = -1;
        @pred-ref[0] = -1;

        my int @queue;
        @queue.push(0);
        while @queue {
            my int $cur-col = @queue.shift;
            my int $num-refs = @!col-num-refs[$cur-col];
            my int $refs-start = @!col-refs-start[$cur-col];
            loop (my int $i = 0; $i < $num-refs; $i++) {
                my int $ref-idx = $refs-start + $i;
                my int $to = @!ref-tos[$ref-idx];
                if @color[$to] == 0 {
                    @color[$to] = 1;
                    @distances[$to] = @distances[$cur-col] + 1;
                    @pred[$to] = $cur-col;
                    @pred-ref[$to] = $ref-idx;
                    @queue.push($to);
                }
            }
            @color[$cur-col] = 2;
        }

        @!bfs-distances := @distances;
        @!bfs-preds := @pred;
        @!bfs-pred-refs := @pred-ref;
    }
}

class MyLittleBuffer {
    has $!buffer = Buf.new();
    has $.fh;

    method gimme(int $size) {
        if nqp::elems(nqp::decont($!buffer)) > $size {
            $!buffer;
        } else {
            $!buffer.splice(nqp::elems(nqp::decont($!buffer)), 0, $!fh.read(4096));
            $!buffer;
        }
    }

    method seek(|c) {
        $!fh.seek(|c);
        $!buffer = Buf.new();
    }

    method exactly(int $size) {
        self.gimme($size);
        Buf.new($!buffer.splice(0, $size));
    }
    method tell {
        $!fh.tell - nqp::elems(nqp::decont($!buffer))
    }
}

sub readSizedInt64(@buf) {
    #my $bytesize = 8;
    #my @buf := $fh.gimme(8);
    #die "expected $bytesize bytes, but got { @buf.elems() }" unless @buf.elems >= $bytesize;

    my int64 $result =
            nqp::add_i nqp::shift_i(@buf),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf),  8),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf), 16),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf), 24),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf), 32),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf), 40),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf), 48),
                       nqp::bitshiftl_i(nqp::shift_i(@buf), 56)
}
sub readSizedInt32(@buf) {
    #my $bytesize = 4;
    #my @buf := $fh.gimme(4);
    #die "expected $bytesize bytes, but got { @buf.elems() }" unless @buf.elems >= $bytesize;

    my int64 $result =
            nqp::add_i nqp::shift_i(@buf),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf),  8),
            nqp::add_i nqp::bitshiftl_i(nqp::shift_i(@buf), 16),
                       nqp::bitshiftl_i(nqp::shift_i(@buf), 24)
}
sub readSizedInt16(@buf) {
    #my $bytesize = 2;
    #my @buf := $fh.gimme(2);
    #die "expected $bytesize bytes, but got { @buf.elems() }" unless @buf.elems >= $bytesize;

    my int64 $result =
            nqp::add_i(nqp::shift_i(@buf),
                       nqp::bitshiftl_i(nqp::shift_i(@buf), 8));
}

submethod BUILD(IO::Path :$file = die "Must construct model with a file") {
    # Pull data from the file.
    my %top-level;
    my @snapshots;
    my $cur-snapshot-hash;

    $!version = 1;

    try {
        my $fh = $file.open(:r, :enc<latin1>);
        if $fh.readchars(16) eq "MoarHeapDumpv002" {
            $!version = 2;
        }
        LEAVE $fh.close;
        CATCH { .say }
    }

    if $!version == 1 {
        for $file.lines.kv -> $lineno, $_ {
            # Empty or comment
            when /^ \s* ['#' .*]? $/ {
                next;
            }

            # Data item
            when /^ (\w+) ':' \s*/ {
                my $key = ~$0;
                my $value = .substr($/.chars);
                with $cur-snapshot-hash {
                    .{$key} = $value;
                }
                else {
                    %top-level{$key} = $value;
                }
            }

            # Snapshot heading
            when /^ snapshot \s+ \d+ \s* $/ {
                push @snapshots, $cur-snapshot-hash := {};
            }

            # Confused
            default {
                die "Confused by heap snapshot line {$lineno + 1}";
            }
        }

        # Sanity check.
        sub want-key(%hash, $key, $where = "in the snapshot file header") {
            unless %hash{$key}:exists {
                die "Seems there's a missing $key entry $where"
            }
        }
        want-key(%top-level, 'strings');
        want-key(%top-level, 'types');
        want-key(%top-level, 'static_frames');
        for @snapshots.kv -> $idx, %snapshot {
            want-key(%snapshot, 'collectables', "in snapshot $idx");
            want-key(%snapshot, 'references', "in snapshot $idx");
        }

        # Set off background parsing of the headers, and stash unparsed snapshots.
        $!strings-promise = start from-json(%top-level<strings>).list;
        $!types-promise = start self!parse-types(%top-level<types>);
        $!static-frames-promise = start self!parse-static-frames(%top-level<static_frames>);
        @!unparsed-snapshots = @snapshots;
    }
    elsif $!version == 2 {
        # The writer emits an incremental strings/types/frames section group
        # after every snapshot (holding whatever is new since the last group),
        # plus a final empty group before the index. The index only records
        # the size of the last group written, so the sections must be located
        # by walking the file. Types and frames sections carry their entry
        # count; the strings section does not (its count field is the number
        # of strings written before it), so it is scanned entry by entry
        # until the types header shows up at a string boundary.
        my $raw = $file.open(:r, :bin);
        my $fsize = $file.s;
        sub u64-at($pos) {
            $raw.seek($pos, SeekFromBeginning);
            my $buf = $raw.read(8);
            die "unexpected end of file at $pos" unless $buf.elems == 8;
            readSizedInt64($buf)
        }
        sub tag-at($pos) {
            $raw.seek($pos, SeekFromBeginning);
            $raw.read(4).decode("latin1")
        }

        my $snapshot_entry_count = u64-at($fsize - 8);
        my $toc-pos = $fsize - 8 * 4 - 8 * 4 * $snapshot_entry_count;

        my (@str-spans, @type-spans, @frame-spans);
        sub walk-section-group($start) {
            my $pos = $start;
            die "expected a strings header at $pos" unless tag-at($pos) eq 'strs';
            my $str-start = $pos + 4 + 8;
            $pos = $str-start;
            until tag-at($pos) eq 'type' && u64-at($pos + 12) == 16 {
                $pos += 8 + u64-at($pos);
            }
            @str-spans.push($(+$str-start, +$pos));
            my $type-count = u64-at($pos + 4);
            @type-spans.push($($pos + 20, $type-count));
            $pos += 20 + 16 * $type-count;
            die "expected a frames header at $pos" unless tag-at($pos) eq 'fram';
            my $frame-count = u64-at($pos + 4);
            @frame-spans.push($($pos + 20, $frame-count));
            $pos + 20 + 32 * $frame-count
        }

        my $snapshot-position = 16;
        @!unparsed-snapshots = do for ^$snapshot_entry_count -> $i {
            my $entry = $toc-pos + 8 * 4 * $i;
            my ($coll-size, $refs-size, $refs-mid) = u64-at($entry), u64-at($entry + 8), u64-at($entry + 16);
            my $collpos = $snapshot-position;
            my $refspos = $collpos + $coll-size;
            my $halfrefpos = $refspos + $refs-mid;
            my $incrementalpos = $refspos + $refs-size;
            $snapshot-position = walk-section-group($incrementalpos);
            [$collpos, $halfrefpos, $refspos, $incrementalpos, $file];
        }
        $raw.close;

        $!strings-promise       = start self!parse-strings-ver2($file, @str-spans);
        $!types-promise         = start self!parse-types-ver2($file, @type-spans);
        $!static-frames-promise = start self!parse-static-frames-ver2($file, @frame-spans);
    }
}

sub expect-header($fh, $name, $text = $name.substr(0, 4)) {
    my $result = $fh.exactly($text.chars).decode("latin1");
    die "expected the $name header at 0x{ ($fh.tell - $text.chars).base(16) }, but got $result.raku() instead." unless $result eq $text;
}

method !parse-strings-ver2($file, @spans) {
    my $fh = $file.open(:r, :bin);
    my @strings;
    for @spans -> ($start, $end) {
        $fh.seek($start, SeekFromBeginning);
        my $pos = $start;
        while $pos < $end {
            my $length = readSizedInt64($fh.read(8));
            @strings.push: $length ?? $fh.read($length).decode("utf8") !! "";
            $pos += 8 + $length;
        }
    }
    $fh.close;
    @strings
}

# The ver2 writer copies eight bytes from each four byte struct field, so
# files written since the fields shrank hold each record as interleaved
# 32 bit values with the second field doubled. Files from before that hold
# true 64 bit fields. Told apart by the doubled field.
method !parse-types-ver2($file, @spans) {
    my $fh = $file.open(:r, :bin);
    my int @repr-name-indexes;
    my int @type-name-indexes;
    for @spans -> ($start, $count) {
        next unless $count;
        $fh.seek($start, SeekFromBeginning);
        my $buf = $fh.read(16 * $count);
        my $interleaved = $buf.read-uint32(4, LittleEndian) == $buf.read-uint32(8, LittleEndian);
        for ^$count -> $i {
            my $off = 16 * $i;
            if $interleaved {
                @repr-name-indexes.push($buf.read-uint32($off,     LittleEndian));
                @type-name-indexes.push($buf.read-uint32($off + 4, LittleEndian));
            }
            else {
                @repr-name-indexes.push($buf.read-uint64($off,     LittleEndian));
                @type-name-indexes.push($buf.read-uint64($off + 8, LittleEndian));
            }
        }
    }
    $fh.close;
    Types.new(:@repr-name-indexes, :@type-name-indexes, strings => await $!strings-promise);
}
method !parse-static-frames-ver2($file, @spans) {
    my $fh = $file.open(:r, :bin);
    my int @name-indexes;
    my int @cuid-indexes;
    my int32 @lines;
    my int @file-indexes;
    for @spans -> ($start, $count) {
        next unless $count;
        $fh.seek($start, SeekFromBeginning);
        my $buf = $fh.read(32 * $count);
        my $interleaved = $buf.read-uint32(4, LittleEndian) == $buf.read-uint32(8, LittleEndian);
        for ^$count -> $i {
            my $off = 32 * $i;
            if $interleaved {
                @name-indexes.push($buf.read-uint32($off,      LittleEndian));
                @cuid-indexes.push($buf.read-uint32($off +  4, LittleEndian));
                @lines       .push($buf.read-uint32($off + 12, LittleEndian));
                @file-indexes.push($buf.read-uint32($off + 20, LittleEndian));
            }
            else {
                @name-indexes.push($buf.read-uint64($off,      LittleEndian));
                @cuid-indexes.push($buf.read-uint64($off +  8, LittleEndian));
                @lines       .push($buf.read-uint64($off + 16, LittleEndian));
                @file-indexes.push($buf.read-uint64($off + 24, LittleEndian));
            }
        }
    }
    $fh.close;
    StaticFrames.new(
        :@name-indexes, :@cuid-indexes, :@lines, :@file-indexes,
        strings => await $!strings-promise
    )
}


method !parse-types($types-str) {
    my int @repr-name-indexes;
    my int @type-name-indexes;
    for $types-str.split(';') {
        my @pieces := .split(',').List;
        @repr-name-indexes.push(@pieces[0].Int);
        @type-name-indexes.push(@pieces[1].Int);
    }
    Types.new(
        :@repr-name-indexes, :@type-name-indexes,
        strings => await $!strings-promise
    )
}

method !parse-static-frames($sf-str) {
    my int @name-indexes;
    my int @cuid-indexes;
    my int32 @lines;
    my int @file-indexes;
    for $sf-str.split(';') {
        my @pieces := .split(',').List;
        @name-indexes.push(@pieces[0].Int);
        @cuid-indexes.push(@pieces[1].Int);
        @lines.push(@pieces[2].Int);
        @file-indexes.push(@pieces[3].Int);
    }
    StaticFrames.new(
        :@name-indexes, :@cuid-indexes, :@lines, :@file-indexes,
        strings => await $!strings-promise
    )
}

method num-snapshots() {
    @!unparsed-snapshots.elems
}

enum SnapshotStatus is export <Preparing Ready>;

method prepare-snapshot($index) {
    with @!snapshot-promises[$index] -> $prom {
        given $prom.status {
            when Kept { Ready }
            when Broken { await $prom }
            default { Preparing }
        }
    }
    else {
        with @!unparsed-snapshots[$index] {
            @!snapshot-promises[$index] = start self!parse-snapshot($_);
            Preparing
        }
        else {
            die "No such snapshot $index"
        }
    }
}

method get-snapshot($index) {
    await @!snapshot-promises[$index] //= start self!parse-snapshot(
        @!unparsed-snapshots[$index]
    )
}

method !parse-snapshot($snapshot-task) {
    my $col-data = start {
        my int8 @col-kinds;
        my int @col-desc-indexes;
        my int16 @col-size;
        my int @col-unmanaged-size;
        my int @col-refs-start;
        my int32 @col-num-refs;
        my int $num-objects;
        my int $num-type-objects;
        my int $num-stables;
        my int $num-frames;
        my int $total-size;

        my @collectable-pieces = do {
            if $!version == 1 {
                $snapshot-task<collectables>.split(";").map({
                    my uint64 @pieces = .split(",").map(*.Int);
                })
            }
            elsif $!version == 2 {
                my $fh := MyLittleBuffer.new(fh => $snapshot-task.tail.open(:r, :bin, :buffer(4096)));
                $fh.seek($snapshot-task[0], SeekFromBeginning);
                expect-header($fh, "collectables");
                my ($count, $size-per-collectable) = readSizedInt64($fh.gimme(8)) xx 2;

                my $startpos = $snapshot-task[0] + 4 + 16;
                my $first-half-count = $count div 2;

                my $second-fh := MyLittleBuffer.new(fh => $snapshot-task.tail.open(:r, :bin, :buffer(4096)));
                $second-fh.seek($startpos + $first-half-count * $size-per-collectable, SeekFromBeginning);
                await start {
                        do for ^$first-half-count {
                            my @buf := $fh.gimme(2 + 4 + 2 + 8 + 8 + 4);
                            my uint64 @result;
                            nqp::push_i(@result, readSizedInt16(@buf));
                            nqp::push_i(@result, readSizedInt32(@buf));
                            nqp::push_i(@result, readSizedInt16(@buf));
                            nqp::push_i(@result, readSizedInt64(@buf));
                            nqp::push_i(@result, readSizedInt64(@buf));
                            nqp::push_i(@result, readSizedInt32(@buf));
                            @result;
                        }.Slip
                    },
                    start {
                        do for ^($count - $first-half-count) {
                            my @buf := $second-fh.gimme(2 + 4 + 2 + 8 + 8 + 4);
                            my uint64 @result;
                            nqp::push_i(@result, readSizedInt16(@buf)),
                            nqp::push_i(@result, readSizedInt32(@buf)),
                            nqp::push_i(@result, readSizedInt16(@buf)),
                            nqp::push_i(@result, readSizedInt64(@buf)),
                            nqp::push_i(@result, readSizedInt64(@buf)),
                            nqp::push_i(@result, readSizedInt32(@buf));
                            @result;
                        }.Slip
                    }
            }
        }

        for @collectable-pieces -> @pieces {
            my int $kind = nqp::shift_i(@pieces);

            nqp::push_i(@col-kinds, $kind);

            if    $kind == 1 { $num-objects++ }
            elsif $kind == 2 { $num-type-objects++ }
            elsif $kind == 3 { $num-stables++ }
            elsif $kind == 4 { $num-frames++ }

            nqp::push_i(@col-desc-indexes, nqp::shift_i(@pieces));

            my int $size = nqp::shift_i(@pieces);
            nqp::push_i(@col-size, $size);
            my int $unmanaged-size = nqp::shift_i(@pieces);
            nqp::push_i(@col-unmanaged-size, $unmanaged-size);
            $total-size += $size + $unmanaged-size;

            nqp::push_i(@col-refs-start, nqp::shift_i(@pieces));
            nqp::push_i(@col-num-refs, nqp::shift_i(@pieces));
        }
        CATCH {
            .say
        }
        hash(
            :@col-kinds, :@col-desc-indexes, :@col-size, :@col-unmanaged-size,
            :@col-refs-start, :@col-num-refs, :$num-objects, :$num-type-objects,
            :$num-stables, :$num-frames, :$total-size
        )
    }

    my $ref-data = start {
        my int8 @ref-kinds;
        my int @ref-indexes;
        my int @ref-tos;

        if $!version == 1 {
            for $snapshot-task<references>.split(";") {
                my int @pieces = .split(",").map(*.Int);
                @ref-kinds.push(@pieces.shift);
                @ref-indexes.push(@pieces.shift);
                @ref-tos.push(@pieces.shift);
            }
        }
        elsif $!version == 2 {
            sub grab_n_refs_starting_at($n, $pos, \ref-kinds, \ref-indexes, \ref-tos) {
                my $fh := MyLittleBuffer.new(fh => $snapshot-task.tail.open(:r, :bin, :buffer(4096)));
                $fh.seek($pos, SeekFromBeginning);

                # The .Int works around indexing a writable Buf handing back
                # a uint reference that a native int assignment rejects.
                my int $size = $fh.exactly(1)[0].Int;

                for ^$n {
                    my @buf;
                    if $size == 54 { # "6"
                        @buf := $fh.gimme(18);
                        nqp::push_i(ref-kinds, nqp::shift_i(@buf));
                        nqp::push_i(ref-indexes, readSizedInt64(@buf));
                        nqp::push_i(ref-tos, readSizedInt64(@buf));
                        $size = nqp::shift_i(@buf);
                    }
                    elsif $size == 51 { # "3"
                        @buf := $fh.gimme(10);
                        nqp::push_i(ref-kinds, nqp::shift_i(@buf));
                        nqp::push_i(ref-indexes, readSizedInt32(@buf));
                        nqp::push_i(ref-tos, readSizedInt32(@buf));
                        $size = nqp::shift_i(@buf);
                    }
                    elsif $size == 49 { # "1"
                        @buf := $fh.gimme(6);
                        nqp::push_i(ref-kinds, nqp::shift_i(@buf));
                        nqp::push_i(ref-indexes, readSizedInt16(@buf));
                        nqp::push_i(ref-tos, readSizedInt16(@buf));
                        $size = nqp::shift_i(@buf);
                    }
                    elsif $size == 48 { # "0"
                        @buf := $fh.gimme(4);
                        nqp::push_i(ref-kinds, nqp::shift_i(@buf));
                        nqp::push_i(ref-indexes, nqp::shift_i(@buf));
                        nqp::push_i(ref-tos, nqp::shift_i(@buf));
                        $size = nqp::shift_i(@buf);
                    }
                    else {
                        die "unexpected size indicator in references blob: $size ($size.chr())";
                    }
                }
            }
            my $fh := MyLittleBuffer.new(fh => $snapshot-task.tail.open(:r, :bin, :buffer(4096)));
            $fh.seek($snapshot-task[2], SeekFromBeginning);
            expect-header($fh, "references", "refs");
            my ($count, $size-per-reference) = readSizedInt64($fh.gimme(8)) xx 2;
            $fh.fh.close;
            my int8 @ref-kinds-second;
            my int @ref-indexes-second;
            my int @ref-tos-second;
            await start {
                    grab_n_refs_starting_at(
                        $count div 2,
                        $snapshot-task[2] + 4 + 16,
                        @ref-kinds, @ref-indexes, @ref-tos);
                },
                start {
                    grab_n_refs_starting_at(
                        $count - $count div 2,
                        $snapshot-task[1],
                        @ref-kinds-second, @ref-indexes-second, @ref-tos-second);
                };
            await start { @ref-kinds.splice(+@ref-kinds, 0, @ref-kinds-second); },
                  start { @ref-indexes.splice(+@ref-indexes, 0, @ref-indexes-second); },
                  start { @ref-tos.splice(+@ref-tos, 0, @ref-tos-second); };
        }
        CATCH {
            .say
        }
        hash(:@ref-kinds, :@ref-indexes, :@ref-tos)
    }

    Snapshot.new(
        |(await $col-data),
        |(await $ref-data),
        strings => await($!strings-promise),
        types => await($!types-promise),
        static-frames => await($!static-frames-promise)
    )
}

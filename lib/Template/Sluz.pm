# Copyright (C) 2025  Scott Baker <scott@perturb.org>
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

package Template::Sluz;

use strict;
use warnings;
use 5.016;

use File::Basename qw(dirname);
use autouse 'Carp' => qw(croak);
use Exporter qw(import);

use constant SLUZ_INLINE => 'INLINE_TEMPLATE';
our @EXPORT = qw(SLUZ_INLINE);

our $VERSION = 'v0.9.8';

# Template used to emit a single variable value into a compiled foreach
# body.  It mirrors the interpreter's output rules exactly:
#   ARRAY ref -> "ARRAY", HASH ref -> "HASH", undef -> "", anything else
#   -> the value itself (HTML-escaped when auto_escape is on).
my $VAL_TMPL = q[{ my $v = %s; $ret .= (!ref($v) ? ($ae ? Template::Sluz::escape($v // '') : ($v // '')) : (ref($v) eq 'ARRAY' ? 'ARRAY' : (ref($v) eq 'HASH' ? 'HASH' : $v))); }];

# Comparison operators are dispatched by integer code in the hot paths
# so that no string comparison is needed at render time.
my %OP_CODE = (
    'eq' => 0, 'ne' => 1,
    '==' => 2, '!=' => 3, '>' => 4, '<' => 5, '>=' => 6, '<=' => 7,
);
my @OP_STR = qw(eq ne == != > < >= <=);

################################################################################
# Built-in Sluz functions that can be used in templates
################################################################################

sub count {
    my $v = shift;

    if (ref $v eq 'ARRAY') {
        return scalar @$v;
    }

    if (ref $v eq 'HASH') {
        return scalar(keys %$v);
    }

    if (defined $v) { return 1 }

    return 0;
}

sub join {
    my $arr  = shift();
    my $glue = shift() // ', ';

    return CORE::join($glue, @$arr);
}

################################################################################
################################################################################

sub new {
    my $class = shift;
    my %args  = @_;
    my $self  = {
        tpl_file            => undef,
        inc_tpl_file        => undef,
        auto_escape         => $args{auto_escape} // 0,
        tpl_vars            => {},
        parent_tpl          => undef,
        var_prefix          => 'sluz_pfx',
        perl_file           => undef,
        perl_file_dir       => undef,
        char_pos            => -1,
        open_delim          => '{',
        close_delim         => '}',
        _sub_cache          => {},
        __S                 => {}, # Cached prefixed var hash used by _peval
        _convert_cache      => {}, # Cached _convert_vars results (avoids re-running regex on repeated expressions)
        _blocks_cache       => {}, # Cached _get_blocks results (avoids re-tokenizing if payloads in loops)
        _if_rules_cache     => {}, # Cached parsed {if} rules (avoids re-parsing same if block in loops)
        _mod_cache          => {}, # Cached resolved modifier coderefs keyed by func name
        _classify_cache     => {}, # Cached _classify shapes for converted expressions (skips regex on repeat calls)
        _src_shape_cache    => {}, # Cached foreach source expression shapes (avoids _peval per render)
        _mod_chain_cache    => {}, # Cached parsed modifier chains (crefs + literal params resolved once)
        _inline_cache       => {}, # Cached _get_inline_content results keyed by perl_file
        _foreach_plans      => {}, # Cached foreach plans (blocks + compiled renderer) keyed by loop vars + payload
    };

    bless $self, $class;
    $self->_precompute_tags();
    return $self;
}

sub assign {
    my $self = shift;

    # Accept either a hashref: assign($hash_ref)
    # Or a key-value list: assign(name => 'Scott', age => 42)
    my %h;
    if (@_ == 1 && ref $_[0] eq 'HASH') {
        %h = %{$_[0]};
    } elsif (@_ % 2 == 0) {
        %h = @_;
    } else {
        $self->_error_out("Invalid assign. Must be a key/value or hash", 18956);
    }

    @{$self->{tpl_vars}}{keys %h} = values %h;
    foreach my $k (keys %h) {
        $self->{__S}{"$self->{var_prefix}_$k"} = $h{$k};
    }
}

sub fetch {
    my $self     = shift;
    my $tpl_file = shift // SLUZ_INLINE;
    my $parent   = shift;

    if (!$self->{perl_file}) {
        $self->{perl_file}     = $self->_get_perl_file;
        $self->{perl_file_dir} = dirname($self->{perl_file});
    }

    my $parent_tpl;
    if (defined $parent) {
        $parent_tpl = $parent;
    } else {
        $parent_tpl = $self->{parent_tpl};
    }

    if ($parent_tpl) {
        $self->assign('__CHILD_TPL', $tpl_file);
        $tpl_file = $parent_tpl;
    }

    my $str    = $self->_get_tpl_content($tpl_file);
    my $blocks = $self->_get_blocks_ref($str);
    my $html   = $self->_process_blocks($blocks);

    return $html;
}

sub parse {
    my $self = shift;
    return $self->fetch(@_);
}

sub display {
    my $self = shift;
    print $self->fetch(@_);
}

# Parse a string instead of a file
sub parse_string {
    my $self    = shift;
    my $tpl_str = shift // '';
    my $blocks  = $self->_get_blocks_ref($tpl_str);

    return $self->_process_blocks($blocks);
}

# Getter/setter for parent TPL
sub parent_tpl {
    my $self = shift;

    if (@_) {
        $self->{parent_tpl} = shift;
    }

    return $self->{parent_tpl};
}

sub set_delimiters {
    my $self  = shift;
    my $open  = shift;
    my $close = shift;

    if (!defined $open || !defined $close) {
        $self->_error_out("set_delimiters requires both open and close delimiter arguments", 51234);
    }

    if (!length($open) || !length($close)) {
        $self->_error_out("Delimiters must be non-empty strings", 51237);
    }

    if ($open eq $close) {
        $self->_error_out("Open and close delimiters must be different strings", 51236);
    }

    if (length($open) != length($close) || $open =~ /\s/ || $close =~ /\s/) {
        $self->_error_out("Delimiters must be the same length and contain no whitespace", 51237);
    }

    $self->{open_delim}  = $open;
    $self->{close_delim} = $close;

    $self->_precompute_tags();

    # Clear all caches since results are delimiter-dependent
    $self->{$_} = {} for grep { /_cache\z|_plans\z/ } keys %$self;

    return;
}

# Dive down an array or hashref using our dotted syntax
sub array_dive {
    my $self     = shift;
    my $needle   = shift;
    my $haystack = shift;

    if (!defined $needle || !defined $haystack) { return undef }

    # Quick path: needle is a direct key in the hash
    if (exists $haystack->{$needle}) {
        return $haystack->{$needle};
    }

    # Split parts are cached per needle, so the dotted path is only
    # scanned once per distinct name.
    my $parts = $self->{_dive_parts_cache}{$needle}
             // ($self->{_dive_parts_cache}{$needle} = [split /\./, $needle]);

    # Fast path: exactly one dot and a hash -> hash walk (the common
    # case, e.g. "config.theme"). Missing keys yield undef exactly like
    # the generic walk below.
    if (@$parts == 2 && length $parts->[0] && length $parts->[1]
        && ref $haystack eq 'HASH') {
        my $mid = $haystack->{$parts->[0]};
        if (ref $mid eq 'HASH') {
            return $mid->{$parts->[1]};
        }
        if (!defined $mid) { return undef }
        # ARRAY or scalar first level: fall through to the generic walk
    }

    # Walk dotted path (e.g. "user.address.city") through nested
    # structures.
    my $arr = $haystack;

    foreach my $elem (@$parts) {
        if (!defined $arr) { return undef }
        if (ref $arr eq 'ARRAY') {
            if (!($elem =~ /^\d+$/ && $elem < @$arr)) { return undef }
            $arr = $arr->[$elem];
        } elsif (ref $arr eq 'HASH') {
            if (!exists $arr->{$elem}) { return undef }
            $arr = $arr->{$elem};
        } else {
            return undef;
        }
    }
    return $arr;
}

# HTML-escape a string for safe output. Encodes & < > " ' to entities.
# Usable as a modifier: {$var|escape} or as a callable: {escape($var)}
sub escape {
    my $str = shift // '';

    if (ref $str eq 'ARRAY') { return 'ARRAY' }
    if (ref $str eq 'HASH')  { return 'HASH' }

    # Most values carry no special characters; one detection scan skips
    # all five substitution passes in the common case.
    if ($str =~ /[<>&"']/) {
        $str =~ s/&/&amp;/g;
        $str =~ s/</&lt;/g;
        $str =~ s/>/&gt;/g;
        $str =~ s/"/&quot;/g;
        $str =~ s/'/&#x27;/g;
    }

    return $str;
}

# Bypass auto-escaping when auto_escape is on: {$var|noescape} or {$var|raw}
sub noescape {
    return shift;
}

{ no warnings 'once'; *raw = \&noescape; }

sub ltrim_one {
    my $self = shift;
    my $str  = shift // '';
    my $char = shift;

    if (length $str && substr($str, 0, 1) eq $char) {
        return substr($str, 1);
    }

    return $str;
}

sub find_ending_tag {
    my $self      = shift;
    my $haystack  = shift // '';
    my $open_tag  = shift;
    my $close_tag = shift;

    # Find the first close tag; if there's only one open tag before it, we're done
    my $pos = index($haystack, $close_tag);
    if ($pos < 0) { return undef }

    my $substr     = substr($haystack, 0, $pos);
    # () = forces list context so $open_count is the match count
    my $open_count = () = $substr =~ /\Q$open_tag\E/g;
    if ($open_count == 1) { return $pos }

    # Nested tags: scan forward through subsequent close tags until
    # open/close counts balance (max 5 nesting levels)
    my $close_len = length $close_tag;
    my $offset    = $pos + $close_len;

    foreach (0 .. 4) {
        $pos = index($haystack, $close_tag, $offset);
        if ($pos < 0) { return undef }

        $substr = substr($haystack, 0, $pos + $close_len);

        # () = forces list context so $open_count is the match count
        $open_count     = () = $substr =~ /\Q$open_tag\E/g;
        my $close_count = () = $substr =~ /\Q$close_tag\E/g;

        if ($open_count == $close_count) { return $pos }

        $offset = $pos + $close_len;
    }

    return undef;
}

sub get_tokens {
    my $self = shift;
    my $str  = shift // '';

    my $o = quotemeta($self->{open_delim});
    my $c = quotemeta($self->{close_delim});

    # split into text/block tokens; capture keeps the {..} blocks
    # Tempered dot: a token ends at the first full close delimiter, which
    # a character class would get wrong for multi-character delimiters.
    my @tokens = split /($o(?:(?!$c).)+$c)/s, $str;
    @tokens    = grep { defined && length } @tokens;

    return @tokens;
}

sub is_if_token {
    my $self = shift;
    my $str  = shift // '';

    if ($str eq $self->{_tag_else})     { return 1 }
    if ($str eq $self->{_tag_if_close}) { return 1 }

    # Token starts with '{if ' or '{elseif ', i.e. an opening conditional tag
    if (index($str, $self->{_tag_if}) == 0 || index($str, $self->{_tag_elseif}) == 0) {
        my $inner = substr($str, length($self->{open_delim}));

        $inner =~ s/^\S+\s+//;  # strip 'if ' or 'elseif '
        $inner =~ s/\Q$self->{close_delim}\E$//;

        return $inner;
    }

    return '';
}

# -------------------------------------------------------------------
# Private methods
# -------------------------------------------------------------------

sub _precompute_tags {
    my $self = shift;
    my $o    = $self->{open_delim};
    my $c    = $self->{close_delim};

    # Tag strings
    $self->{_tag_if}              = "${o}if ";
    $self->{_tag_if_close}        = "${o}/if${c}";
    $self->{_tag_else}            = "${o}else${c}";
    $self->{_tag_elseif}          = "${o}elseif ";
    $self->{_tag_foreach}         = "${o}foreach ";
    $self->{_tag_foreach_close}   = "${o}/foreach${c}";
    $self->{_tag_include}         = "${o}include ";
    $self->{_tag_literal}         = "${o}literal${c}";
    $self->{_tag_literal_close}   = "${o}/literal${c}";
    $self->{_tag_comment_open}    = "${o}*";
    $self->{_tag_comment_close}   = "*${c}";

    # Precomputed tag lengths (avoids repeated length() calls in hot loops)
    $self->{_tag_if_len}            = length($self->{_tag_if});
    $self->{_tag_if_close_len}      = length($self->{_tag_if_close});
    $self->{_tag_foreach_len}       = length($self->{_tag_foreach});
    $self->{_tag_include_len}       = length($self->{_tag_include});
    $self->{_tag_literal_len}       = length($self->{_tag_literal});
    $self->{_tag_literal_close_len} = length($self->{_tag_literal_close});

    # Precompiled space-guard regex (avoids per-open-delimiter regex compile)
    my $od_qr = quotemeta($o);
    my $cd_qr = quotemeta($c);
    $self->{_space_guard_re} = qr/\s(?:$od_qr|$cd_qr)\s/;

    # Precompiled variable regex: {$var} or {$var.dot.path} or {$var|modifiers...}.
    # A variable name is word chars and dots, optionally followed by a
    # modifier chain. Anything else (e.g. {$x - 3}) is an expression block.
    $self->{_re_var_full}   = qr/^\Q$o\E\$(\w[\w.]*(?:\|.*)?)\Q$c\E$/;

    # Precompiled foreach regex
    $self->{_re_foreach} = qr/^\Q$o\Eforeach (\$\w[\w.]*) as \$(\w+)(?: => \$(\w+))?\Q$c\E(.+)\Q$o\E\/foreach\Q$c\E$/s;

    # Precompiled literal regex
    $self->{_re_literal} = qr/^\Q$o\Eliteral\Q$c\E(.+)\Q$o\E\/literal\Q$c\E$/s;

    # Precompiled expression catch-all regex
    $self->{_re_expr} = qr/^\Q$o\E(.+)\Q$c\E$/s;

    # Precompiled comparison against a dotted path, e.g.
    # $__S->{sluz_pfx_user}->{role} eq "admin"
    my $pfx_qr = quotemeta($self->{var_prefix});
    $self->{_re_cmp_dotted} = qr/^\$__S->\{${pfx_qr}_(\w+)\}->\{(\w+)\}\s*(==|!=|eq|ne|>=|<=|>|<)\s*(?:"([^"]*)"|'([^']*)'|(-?\d+(?:\.\d+)?))$/;

    # Key prefix used to look a variable up in the __S hash
    $self->{_prefix} = $self->{var_prefix} . '_';

    # Precompiled simple if regex (no else/elseif)
    $self->{_re_if_simple} = qr/\Q$o\Eif (.+?)\Q$c\E(.+)\Q$o\E\/if\Q$c\E/s;

    # Precomputed delimiter lengths for fast delimiter checks
    $self->{_od_len}      = length($o);
    $self->{_cd_len}      = length($c);

    # Precompiled modifier-split regexes (avoids per-modifier-call recompile)
    $self->{_pipe_re}  = qr/\|(?![^"]*"(?:(?:[^"]*"){2})*[^"]*$)(?![^']*'(?:(?:[^']*'){2})*[^']*$)/;
    $self->{_comma_re} = qr/,(?=(?:[^"]*"[^"]*")*[^"]*$)(?=(?:[^']*'[^']*')*[^']*$)/;

    return;
}

sub _get_perl_file {
    my $self = shift;
    my $i    = 0;
    my $file;

    while (caller($i)) {
        $file = (caller($i))[1];
        $i++;
    }

    return $file || __FILE__;
}

sub _get_tpl_content {
    my $self     = shift;
    my $tpl_file = shift // '';

    $self->{tpl_file} = $tpl_file;
    my $tf = $tpl_file;

    if ($self->{perl_file_dir}) {
        $tf = $self->{perl_file_dir} . "/$tf";
    }

    if (!length($tpl_file)) {
        $self->_error_out("Template file name is empty", 86801);
    }

    if ($tpl_file eq SLUZ_INLINE) {
        my ($c, $line_offset) = $self->_get_inline_content($self->{perl_file});
        if (defined $c) {
            $self->{tpl_file_display} = $self->{perl_file};
            $self->{tpl_line_offset}  = $line_offset;
            return $c;
        }
        delete $self->{tpl_file_display};
        delete $self->{tpl_line_offset};
        return '';
    } else {
        delete $self->{tpl_file_display};
        delete $self->{tpl_line_offset};
    }

    if ($tf && !-r $tf) {
        $self->_error_out("Unable to load template file `$tf`", 42280);
    }

    if ($tf) {
        local $/;
        open my $fh, '<', $tf or $self->_error_out("Cannot open `$tf`: $!", 13983);
        my $str = <$fh>;
        close $fh;
        return $str // '';
    }

    return '';
}

sub _get_inline_content {
    my $self = shift;
    my $file = shift;

    # Check if it's cached
    if (exists $self->{_inline_cache}{$file}) {
        return @{ $self->{_inline_cache}{$file} };
    }

    # Slurp in the whole file
    local $/;
    open my $fh, '<:raw', $file or return undef;
    my $str = <$fh>;
    close $fh;

    # Look for a __DATA__ marker at the start of a line. A mention inside a
    # comment or string (e.g. "# __DATA__ is below") must not match.
    if ($str !~ /^__DATA__/m) { return undef }
    my $idx = $-[0];

    # Find first \n after the marker (handles both LF and CRLF files)
    my $nl = index($str, "\n", $idx);

    my $before;
    my $content;
    if ($nl < 0) {
        # No newline after marker: data runs to EOF
        $before  = $str;
        $content = '';
    } else {
        $before  = substr($str, 0, $nl + 1);
        $content = substr($str, $nl + 1);
    }

    my $line_offset = $before =~ tr/\n//;

    $self->{_inline_cache}{$file} = [$content, $line_offset];

    return @{ $self->{_inline_cache}{$file} };
}

# -------------------------------------------------------------------
# Tokenizer
# -------------------------------------------------------------------

sub _get_blocks {
    my $self = shift;
    my $str  = shift // '';

    # Check blocks cache — avoids re-tokenizing the same payload string
    # (e.g. an {if} payload re-parsed on every iteration of a {foreach} loop)
    if (exists $self->{_blocks_cache}{$str}) {
        return @{$self->{_blocks_cache}{$str}};
    }

    my $od          = $self->{open_delim};
    my $cd          = $self->{close_delim};
    my $od_len      = $self->{_od_len};
    my $cd_len      = $self->{_cd_len};
    my $tag_if      = $self->{_tag_if};
    my $tag_foreach = $self->{_tag_foreach};
    my $tag_literal = $self->{_tag_literal};
    my $slen        = length $str;
    my $start       = 0;
    my $i;
    my @blocks;

    my $z = index($str, $od);
    if ($z < 0) { $z = $slen }

    for ($i = $z; $i < $slen; $i++) {
        # $i is the start of a candidate delimiter; substr() past the end
        # of the string returns a shorter string, which never compares
        # equal to a non-empty delimiter.
        my $is_open   = substr($str, $i, $od_len) eq $od;
        my $is_closed = substr($str, $i, $cd_len) eq $cd;

        if (!$is_open && !$is_closed) {
            my $next_open  = index($str, $od, $i);
            if ($next_open < 0) { $next_open = $slen }
            my $next_close = index($str, $cd, $i);
            if ($next_close < 0) { $next_close = $slen }
            if ($next_open < $next_close) {
                $i = $next_open - 1;
            } else {
                $i = $next_close - 1;
            }
            next;
        }

        my $has_len    = $start != $i;
        my $is_comment = 0;

        if ($is_open) {
            my $prev_c;
            if ($i > 0) {
                $prev_c = substr($str, $i - 1, 1);
            } else {
                $prev_c = ' ';
            }
            my $next_c;
            if ($i + $od_len < $slen) {
                $next_c = substr($str, $i + $od_len, 1);
            } else {
                $next_c = ' ';
            }
            my $chk = $prev_c . $od . $next_c;
            if ($chk =~ $self->{_space_guard_re}) { $is_open = 0 }
            if ($next_c eq '*') { $is_comment = 1 }
        }

        if ($is_open && $has_len) {
            push @blocks, [substr($str, $start, $i - $start), $i];
            $start = $i;
        } elsif ($is_closed) {
            # $i is the first character of the close delimiter; $close_end
            # is its last, matching the position convention used for the
            # single-character case (where the two are the same).
            my $close_end = $i + $cd_len - 1;
            my $len       = $close_end - $start + 1;
            my $block     = substr($str, $start, $len);

            my $matched_block;
            if    (index($block, $tag_if) == 0)        { $matched_block = 'if'      }
            elsif (index($block, $tag_foreach) == 0)   { $matched_block = 'foreach' }
            elsif (index($block, $tag_literal) == 0)   { $matched_block = 'literal' }

            my $found_close = 0;
            if ($matched_block) {
                my $close_tag     = "${od}/${matched_block}${cd}";
                my $close_tag_len = length $close_tag;
                my $first_literal_close;
                $found_close = 0;
                # Walk successive close delimiters (index() finds each full
                # delimiter, whatever its length) until opens and closes
                # balance; $j is the first character of each candidate.
                my $j = index($str, $cd, $i + 1);
                while ($j >= 0) {
                    my $j_end = $j + $cd_len - 1;

                    # Preserve the first literal close as a fallback when its
                    # payload contains raw {literal} text without a matching
                    # nested close.
                    if ($matched_block eq 'literal' && !defined $first_literal_close) {
                        my $tag_end = substr($str, $j_end - $close_tag_len + 1, $close_tag_len);
                        if ($tag_end eq $close_tag) {
                            $first_literal_close = $j_end;
                        }
                    }

                    my $tmp = substr($str, $start, $j_end - $start + 1);
                    my $oc  = () = $tmp =~ /\Q${od}${matched_block}\E/g;
                    my $cc  = () = $tmp =~ /\Q${close_tag}\E/g;
                    if ($oc == $cc) {
                        $block = $tmp;
                        $found_close = 1;
                        last;
                    }

                    $j = index($str, $cd, $j + 1);
                }
                if (!$found_close) {
                    # A literal payload may itself begin with {literal} without a
                    # matching nested close. In that case its first close ends the
                    # outer literal; a missing close remains an unclosed-tag error.
                    if (defined $first_literal_close) {
                        $block = substr($str, $start, $first_literal_close - $start + 1);
                        $found_close = 1;
                    } else {
                        $block = substr($str, $start);
                    }
                }
            }

            # Whitespace immediately inside the delimiters on EITHER side
            # is a syntax error #50981, since a tag must hug its delimiters
            # (e.g. "{ $foo}", "{$foo }", "{ $foo }"). Only genuine template
            # tags are subject to this rule. A block whose inner content
            # contains either delimiter or ';' is literal text (e.g. a JS
            # snippet "function(foo) { $i = 10; }" under the default
            # delimiters) and is left alone. Comment blocks ({* ... *})
            # are exempt too.
            if (length($block) >= $od_len + $cd_len + 1
                && index($block, $self->{_tag_comment_open}) != 0) {
                my $inner = substr($block, $od_len, length($block) - $od_len - $cd_len);
                if (index($inner, $od) < 0 && index($inner, $cd) < 0 && index($inner, ';') < 0) {
                    my $inner_first = substr($block, $od_len, 1);
                    my $inner_last  = substr($block, length($block) - $cd_len - 1, 1);
                    my $lead_ws = ($inner_first =~ /\s/);
                    my $tail_ws = ($inner_last  =~ /\s/);
                    if ($lead_ws || $tail_ws) {
                        my ($line, $col, $file) = $self->_get_char_location($start, $self->{tpl_file});
                        $self->_error_out(
                            "Whitespace next to delimiter in tag `$block` in `$file` on line #$line",
                            50981
                        );
                    }
                }
            }

            # A {literal} block that sits alone on its own line (the
            # {literal} and {/literal} tags each occupy a line of their
            # own) should not emit the \n belonging to those tag lines.
            # This mirrors the comment-line handling below.
            my $orig_block_len = length($block);

            if ($matched_block && $matched_block eq 'literal' && $found_close) {
                my $ltag  = $self->{_tag_literal};
                my $rtag  = $self->{_tag_literal_close};
                my $l_len = $self->{_tag_literal_len};
                my $r_len = $self->{_tag_literal_close_len};
                my $inner = substr($block, $l_len, length($block) - $l_len - $r_len);

                my $begins_line = ($start == 0) || substr($str, $start - 1, 1) eq "\n";
                my $after_pos   = $start + length($block);
                my $ends_line   = ($after_pos >= $slen) || substr($str, $after_pos, 1) eq "\n";

                if ($begins_line && length($inner) && substr($inner, 0, 1) eq "\n") {
                    $inner = substr($inner, 1);
                }

                if ($ends_line && length($inner) && substr($inner, -1) eq "\n") {
                    $inner = substr($inner, 0, -1);
                }

                $block = $ltag . $inner . $rtag;
            }

            if (length($block)) {
                push @blocks, [$block, $close_end]
            }

            $start += $orig_block_len;
            $i      = $start;
        }

        if ($is_comment) {
            my $end = $self->find_ending_tag(substr($str, $start), $self->{_tag_comment_open}, $self->{_tag_comment_close});
            if (!defined $end) {
                my ($line, $col, $file) = $self->_get_char_location($i, $self->{tpl_file});
                $self->_error_out("Missing closing `$self->{_tag_comment_close}` for comment in `$file` on line #$line", 48724);
            }
            my $after = $start + $end + length($self->{_tag_comment_close});

            my $pre_nl  = ($i == 0 || substr($str, $i - 1, 1) eq "\n");
            my $post_nl = ($after >= $slen || substr($str, $after, 1) eq "\n");
            if ($pre_nl && $post_nl && $after < $slen) {
                $after++;
            }

            $start = $after;
            $i = $start - 1;
        }
    }

    if ($start < $slen) {
        push @blocks, [substr($str, $start), $i];
    }

    # Strip leading newline from text blocks that follow {if} or
    # {foreach} blocks, to avoid double-newlines when the block
    # payload already ends with \n. The strip only happens when the
    # block is written in "block style" — i.e. its content ends with a
    # newline of its own. When the block is written inline (the
    # content sits on the same line as the closing tag) the newline
    # that follows the block is real content and must be kept.
    my $prev_is_if = 0;
    my $tag_foreach_close = $self->{_tag_foreach_close};
    foreach my $i (0 .. $#blocks) {
        my $bstr     = $blocks[$i][0] // '';
        my $cur_is_if = (index($bstr, $tag_if) == 0 || index($bstr, $tag_foreach) == 0);
        if ($prev_is_if) {
            my $prev  = $blocks[$i-1][0] // '';
            my $should_strip = 1;
            if (index($prev, $tag_foreach) == 0) {
                $should_strip = 0;
                if ($prev =~ /^\Q$tag_foreach\E.+?\Q$cd\E(.*)\Q$tag_foreach_close\E$/s) {
                    $should_strip = (substr($1, -1) eq "\n") ? 1 : 0;
                }
            } elsif (index($prev, $tag_if) == 0) {
                $should_strip = $self->_if_block_is_block_style($prev);
            }
            if ($should_strip) {
                $blocks[$i][0] = $self->ltrim_one($bstr, "\n");
            }
        }
        $prev_is_if = $cur_is_if;
    }

    # Pre-classify blocks once so renders dispatch on an integer type
    # instead of re-running substr/regex checks on every parse.
    # type: -1=empty 0=text 1=simple_var 2=mod_var 3=if 4=foreach
    #        5=include 6=literal 7=expr 9=unknown (_process_block fallback)
    my $var_tag      = "${od}\$";
    my $var_tag_len  = $od_len + 1;
    my $tag_if_close = $self->{_tag_if_close};
    my $tag_include  = $self->{_tag_include};
    my $re_var_full  = $self->{_re_var_full};
    my $re_foreach   = $self->{_re_foreach};
    my $re_literal   = $self->{_re_literal};
    my $re_expr      = $self->{_re_expr};
    foreach my $b (@blocks) {
        my $bs = $b->[0];
        if (!length $bs)                          { $b->[2] = -1; next }
        if (substr($bs, 0, $od_len) ne $od)       { $b->[2] = 0;  next }
        if (substr($bs, 0, $var_tag_len) eq $var_tag && $bs =~ $re_var_full) {
            my $inner = $1;
            if (index($inner, '|') < 0) {
                $b->[2] = 1;
                $b->[3] = $inner;
                $b->[4] = (index($inner, '.') >= 0) ? 1 : 0;
            } else {
                $b->[2] = 2;
                $b->[3] = $inner;
            }
            next;
        }
        if (substr($bs, 0, $self->{_tag_if_len}) eq $tag_if
            && substr($bs, -$self->{_tag_if_close_len}) eq $tag_if_close) {
            $b->[2] = 3;
            next;
        }
        if (substr($bs, 0, $self->{_tag_foreach_len}) eq $tag_foreach && $bs =~ $re_foreach) {
            $b->[2] = 4;
            $b->[3] = $1;
            $b->[4] = $2;
            $b->[5] = $3;
            $b->[6] = $4;
            next;
        }
        if (substr($bs, 0, $self->{_tag_include_len}) eq $tag_include) {
            $b->[2] = 5;
            next;
        }
        if (substr($bs, 0, $self->{_tag_literal_len}) eq $tag_literal && $bs =~ $re_literal) {
            $b->[2] = 6;
            $b->[3] = $1;
            next;
        }
        if ($bs =~ $re_expr) {
            $b->[2] = 7;
            $b->[3] = $1;
            next;
        }
        $b->[2] = 9;
    }

    $self->{_blocks_cache}{$str} = \@blocks;
    return @blocks;
}

# Internal callers can reuse the cached arrayref without copying it into a
# temporary list. Keep _get_blocks() list-returning for existing callers.
sub _get_blocks_ref {
    my $self = shift;
    my $str  = shift // '';

    if (!exists $self->{_blocks_cache}{$str}) {
        $self->_get_blocks($str);
    }

    return $self->{_blocks_cache}{$str};
}

sub _process_blocks {
    my $self   = shift;
    my $blocks = shift;
    my $out    = shift;  # Optional: ref to append output to (avoids temp string + concat)

    # Blocks arrive pre-classified from _get_blocks (cached), so dispatch
    # is a plain integer compare — no substr/regex per block per render.
    # type: -1=empty 0=text 1=simple_var 2=mod_var 3=if 4=foreach
    #        5=include 6=literal 7=expr 9=unknown (_process_block fallback)

    my $html   = '';
    my $target = $out // \$html;

    foreach my $x (@$blocks) {
        my $type = $x->[2] // 9;
        if ($type == 0) {
            $$target .= $x->[0];
        } elsif ($type == 1) {
            my $val = $x->[4] ? $self->array_dive($x->[3], $self->{tpl_vars})
                              : $self->{tpl_vars}{$x->[3]};
            if (ref $val eq 'ARRAY')   { $$target .= 'ARRAY' }
            elsif (ref $val eq 'HASH') { $$target .= 'HASH' }
            elsif (defined $val)       { $$target .= ($self->{auto_escape} ? escape($val) : $val) }
        } elsif ($type == 2) {
            $self->{char_pos} = $x->[1];
            $$target .= $self->_variable_block($x->[3]);
        } elsif ($type == 3) {
            $self->{char_pos} = $x->[1];
            $$target .= $self->_if_block($x->[0]);
        } elsif ($type == 4) {
            $self->{char_pos} = $x->[1];
            $$target .= $self->_foreach_block($x->[3], $x->[4], $x->[5], $x->[6]);
        } elsif ($type == 6) {
            $$target .= $x->[3];
        } elsif ($type == 5) {
            $self->{char_pos} = $x->[1];
            $$target .= $self->_include_block($x->[0]);
        } elsif ($type == 7) {
            $self->{char_pos} = $x->[1];
            $$target .= $self->_expression_block($x->[0], $x->[3]);
        } elsif ($type != -1) {
            $$target .= $self->_process_block($x->[0], $x->[1]);
        }
    }

    return $out ? undef : $html;
}

# Fallback for type-9 blocks that _get_blocks classification could not
# classify. Classification already applies the identical dispatch tests
# (variable/if/foreach/include/literal/expression), so reaching this sub
# means they all failed: only the unclosed-tag check and the passthrough
# fallthrough are reachable.
sub _process_block {
    my $self     = shift;
    my $str      = shift // '';
    my $char_pos = shift // -1;

    $self->{char_pos} = $char_pos;

    if (length($str) < $self->{_cd_len}
        || substr($str, -$self->{_cd_len}) ne $self->{close_delim}) {
        my $tag_start = $self->{char_pos} - length($str);
        my ($line, $col, $file) = $self->_get_char_location($tag_start, $self->{tpl_file});
        $self->_error_out("Unclosed tag `$str` in `$file` on line #$line", 45821);
    }

    return $str;
}

# -------------------------------------------------------------------
# Block handlers
# -------------------------------------------------------------------

sub _variable_block {
    my $self = shift;
    my $str  = shift;

    # Fast path: no pipe means no modifier, just resolve the variable.
    # Avoids running the pipe-split regex on every plain variable block.
    if (index($str, '|') < 0) {
        my $ret;
        # Inline simple key lookup (no dots) — skips array_dive method call
        if (index($str, '.') < 0) {
            $ret = $self->{tpl_vars}{$str};
        } else {
            $ret = $self->array_dive($str, $self->{tpl_vars});
        }
        if (ref $ret eq 'ARRAY') { return 'ARRAY' }
        if (ref $ret eq 'HASH')  { return 'HASH' }
        if (defined $ret) { return ($self->{auto_escape} ? escape($ret) : $ret) }
        return '';
    }

    # Modifier chains are parsed once per unique string (crefs resolved,
    # literal params pre-evaluated) and cached; renders just walk the chain.
    my $chain = $self->{_mod_chain_cache}{$str};
    if (!$chain && $str =~ /(.+?)\|(.*)/) {
        $chain = $self->_build_mod_chain($1, $2);
        $self->{_mod_chain_cache}{$str} = $chain;
    }

    return '' if !$chain;

    my $tmp = $chain->{has_dot} ? $self->array_dive($chain->{key}, $self->{tpl_vars})
                                : $self->{tpl_vars}{$chain->{key}};
    # "nothing" is undef or an empty string
    my $is_nothing = (!defined $tmp || (!ref($tmp) && $tmp eq ''));

    my $pre;
    if ($chain->{is_default}) {
        if ($is_nothing) {
            $pre = $self->_eval_shape($chain->{default_shape});
            $pre = '' unless defined $pre;
        } else {
            $pre = $tmp // '';
        }
    } elsif ($is_nothing) {
        return '';
    } else {
        $pre = $tmp;
    }

    # Apply modifiers that follow default: too (e.g. |default:"x"|uc)
    foreach my $step (@{$chain->{steps} // []}) {
        my @params = ($pre);
        foreach my $sh (@{$step->[1]}) {
            if ($sh->[0] == 3) { push @params, $sh->[1] }
            else               { push @params, $self->_eval_shape($sh) }
        }
        $pre = eval { $step->[0]->(@params) };
        if ($@) {
            $self->_error_out("Exception: $@", 79134);
        }
    }

    if ($self->{auto_escape} && !$chain->{seen_noescape} && !$chain->{seen_escape}) {
        return escape($pre);
    }
    return $pre;
}

# Parse a "var|mod|mod:args" string into a cached chain:
#   { key, has_dot, is_default, default_shape, steps, seen_escape, seen_noescape }
# Each step is [cref, [param shapes...]]. Params that classify as literals
# are resolved once at build time (shape kind 3); the rest keep their shape
# for live evaluation each render.
sub _build_mod_chain {
    my $self = shift;
    my $key  = shift;
    my $mod  = shift;

    my $chain = {
        key     => $key,
        has_dot => (index($key, '.') >= 0) ? 1 : 0,
    };

    if (index($mod, 'default:') >= 0) {
        # Support default with optional trailing modifiers: |default:"x"|uc
        # Split pipe-aware (not inside quotes) and locate the default: part.
        my $pipe_re = $self->{_pipe_re};
        my @parts = split $pipe_re, $mod;
        my $def_idx = -1;
        my $def_arg;
        for my $i (0 .. $#parts) {
            if ($parts[$i] =~ /^default:(.*)/s) {
                $def_idx = $i;
                $def_arg = $1;
                last;
            }
        }
        if ($def_idx >= 0) {
            $chain->{is_default}    = 1;
            $chain->{default_shape} = $self->_shape_of($def_arg);

            # Build steps for any modifiers that follow default: (modifiers
            # before default: are ignored, matching PHP).
            my @post = @parts[$def_idx + 1 .. $#parts];
            my ($steps, $seen_escape, $seen_noescape) = $self->_build_mod_steps(\@post, 1);
            $chain->{steps}         = $steps;
            $chain->{seen_escape}   = $seen_escape;
            $chain->{seen_noescape} = $seen_noescape;
            return $chain;
        }
        # Fallback: treat whole suffix as default value (legacy)
        my $dval = $mod;
        $dval =~ s/^.*?default://;
        $chain->{is_default}    = 1;
        $chain->{default_shape} = $self->_shape_of($dval);
        $chain->{steps}         = [];
        $chain->{seen_escape}   = 0;
        $chain->{seen_noescape} = 0;
        return $chain;
    }

    # Split on | not inside double or single quotes (supports chained
    # modifiers like {$x|uc|substr:0,3}). Regex precompiled in
    # _precompute_tags to avoid per-call recompile cost.
    my ($steps, $seen_escape, $seen_noescape)
        = $self->_build_mod_steps([split $self->{_pipe_re}, $mod], 0);

    $chain->{steps}         = $steps;
    $chain->{seen_escape}   = $seen_escape;
    $chain->{seen_noescape} = $seen_noescape;
    return $chain;
}

# Build modifier steps from pipe-split parts. Returns
# (\@steps, $seen_escape, $seen_noescape). The default:-post path skips
# empty parts; the normal path historically does not.
sub _build_mod_steps {
    my $self       = shift;
    my $parts      = shift;
    my $skip_empty = shift;

    my $seen_escape   = 0;
    my $seen_noescape = 0;
    my @steps;

    foreach my $m_part (@$parts) {
        next if $skip_empty && !length $m_part;
        my @x    = split /:/, $m_part, 2;
        my $func = $x[0] // '';

        if ($func eq 'escape')              { $seen_escape   = 1 }
        if ($func eq 'noescape' || $func eq 'raw') { $seen_noescape = 1 }

        my $param_str = $x[1] // '';
        my @shapes;

        if (length $param_str) {
            $self->_check_mod_params($func, $param_str);
            # Split on commas not inside double or single quotes
            # (parameter separator in modifier calls like substr:2,2)
            foreach my $p (split $self->{_comma_re}, $param_str) {
                push @shapes, $self->_shape_of($p);
            }
        }

        # Resolve the modifier coderef once per func name and cache it.
        # Priority: main::, current package (Template::Sluz built-ins),
        # then CORE:: built-in operators.
        my $cref = $self->{_mod_cache}{$func};
        if (!defined $cref) {
            no strict 'refs';

            if    (defined &{"main::$func"}) { $cref = \&{"main::$func"} }
            elsif (defined &{$func})         { $cref = \&{$func}         }
            elsif (defined &{"CORE::$func"}) { $cref = \&{"CORE::$func"} }
            else                             { $cref = 0                 }

            $self->{_mod_cache}{$func} = $cref;
        }

        if (!$cref) {
            my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
            $self->_error_out("Unknown function call `$func` in `$file` on line #$line", 47204);
        }

        push @steps, [$cref, \@shapes];
    }

    return (\@steps, $seen_escape, $seen_noescape);
}

# Evaluate a converted condition expression, reporting eval failures
# as #18933 against the original (unconverted) condition text.
sub _peval_or_error {
    my $self      = shift;
    my $converted = shift;
    my $cond      = shift;

    my ($tmp, $err) = $self->_peval($converted);
    if ($err) {
        my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
        $self->_error_out("Unable to evaluate condition `$cond` in `$file` on line #$line", 18933);
    }
    return $tmp;
}

sub _if_block {
    my $self = shift;
    my $str  = shift;

    my $rules = $self->{_if_rules_cache}{$str} // $self->_build_if_rules($str);

    my $ret = '';
    my $tv  = $self->{tpl_vars};

    foreach my $rule (@$rules) {
        my $shape = $rule->[2];
        my $kind  = $shape->[0];
        my $res;

        if ($kind == 2) {
            # Comparison against a literal: [2, $key, $opc, $right, $numeric]
            # Inlined (not _cmp_apply) — this is a hot path.
            my ($key, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4];
            no warnings;
            my $left = $tv->{$key};
            if ($numeric) {
                if    ($opc == 2) { $res = $left == $right }
                elsif ($opc == 3) { $res = $left != $right }
                elsif ($opc == 4) { $res = $left >  $right }
                elsif ($opc == 5) { $res = $left <  $right }
                elsif ($opc == 6) { $res = $left >= $right }
                else              { $res = $left <= $right }
            } else {
                if ($opc == 0) { $res = $left eq $right }
                else           { $res = $left ne $right }
            }
        } elsif ($kind == 1) {
            # Variable reference: [1, $neg, $key, $converted]
            my ($neg, $key) = @{$shape}[1, 2];
            my $v = $tv->{$key};
            if (defined $v) {
                $res = $neg ? !$v : $v;
            } elsif (exists $tv->{$key}) {
                $res = $neg ? 1 : undef;
            } else {
                $res = $self->_peval_or_error($shape->[3], $rule->[0]);
            }
        } elsif ($kind == 3) {
            $res = $shape->[1];
        } elsif ($kind == 4) {
            # Dotted comparison: [4, $root, $sub, $opc, $right, $numeric, $conv]
            my ($root, $sub, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4, 5];
            my $h = $self->{__S}{$self->{_prefix} . $root};
            if (ref $h eq 'HASH') {
                no warnings;
                my $left = $h->{$sub};
                if ($numeric) {
                    if    ($opc == 2) { $res = $left == $right }
                    elsif ($opc == 3) { $res = $left != $right }
                    elsif ($opc == 4) { $res = $left >  $right }
                    elsif ($opc == 5) { $res = $left <  $right }
                    elsif ($opc == 6) { $res = $left >= $right }
                    else              { $res = $left <= $right }
                } else {
                    if ($opc == 0) { $res = $left eq $right }
                    else           { $res = $left ne $right }
                }
            } else {
                $res = $self->_peval_or_error($shape->[6], $rule->[0]);
            }
        } else {
            $res = $self->_peval_or_error($shape->[1], $rule->[0]);
        }

        if ($res) {
            # The payload's blocks are tokenized once and remembered on
            # the rule, so repeated renders skip the cache lookup.
            my $in_blocks = $rule->[3];
            if (!$in_blocks) {
                my $payload = $rule->[1];
                my $cached  = $self->{_blocks_cache}{$payload};
                $in_blocks  = $cached ? $cached : [$self->_get_blocks($payload)];
                $rule->[3]  = $in_blocks;
            }

            # Pass \$ret to _process_blocks so it appends directly —
            # avoids a temp string allocation + concat per if-payload
            # render.
            $self->_process_blocks($in_blocks, \$ret);

            last;
        }
    }

    return $ret;
}

# Parse an {if}/{elseif}/{else} block into a list of rules. Each rule
# is [condition, payload, shape]: the shape carries a pre-classified
# form of the condition so renders never re-parse it, and the payload
# has a single leading newline stripped, matching how it is rendered.
# Cached per block string.
sub _build_if_rules {
    my $self = shift;
    my $str  = shift;

    my $rules = $self->{_if_rules_cache}{$str};
    return $rules if $rules;

    my $od            = $self->{open_delim};
    my $isimple_start = length($od) + 1;
    my $else_check    = $od . 'else';
    my $is_simple     = index($str, $else_check, $isimple_start) < 0;

    my @parsed;
    if ($is_simple) {
        $str =~ $self->{_re_if_simple};
        my $cond    = $1 // '';
        my $payload = $self->ltrim_one($2 // '', "\n");
        @parsed = ([$cond, $payload]);
    } else {
        my @toks = $self->get_tokens($str);
        @parsed  = $self->_if_rules_from_tokens(\@toks);
    }

    # Pre-resolve each condition's shape once so renders skip
    # _convert_vars/_classify/_peval for simple conditions.
    my @built = map { [ $_->[0], $_->[1], $self->_shape_of($_->[0]) ] } @parsed;

    $rules = \@built;
    $self->{_if_rules_cache}{$str} = $rules;
    return $rules;
}

# True when an {if} block is written in "block style", i.e. every one of
# its branches ends with a newline of its own.  In that case the newline
# that follows the closing {/if} tag is structural and is swallowed, so
# the block does not leave a blank line behind.  A block written inline
# (its content sitting on the same line as the closing tag) keeps the
# newline, since there the newline is the content's own line ending.
sub _if_block_is_block_style {
    my $self = shift;
    my $str  = shift // '';

    my $rules = eval { $self->_build_if_rules($str) };
    # An unparsable block is reported when it is rendered; keep the
    # historical behaviour here and let the error surface later.
    return 1 if !$rules;

    foreach my $rule (@$rules) {
        my $payload = $rule->[1] // '';
        next if !length($payload);
        return 0 if substr($payload, -1) ne "\n";
    }

    return 1;
}

sub _foreach_block {
    my $self     = shift;
    my $src_expr = shift;
    my $okey     = shift;
    my $oval     = shift;
    my $payload  = shift;
    my $plan     = shift;   # optional: an already built plan

    # The plan caches everything about this loop that does not change
    # between renders: the tokenized payload, the per-iteration
    # bookkeeping flags, the save/restore key lists and a compiled
    # renderer for the loop body.
    if (!$plan) {
        my $ckey = defined $oval ? $okey . "\x00" . $oval : $okey;
        my $slot = $self->{_foreach_plans}{$ckey};
        $plan = $slot ? $slot->{$payload} : undef;
        $plan = $self->_foreach_plan($okey, $oval, $payload) if !$plan;
    }

    my $tv = $self->{tpl_vars};
    my $ks = $self->{__S};

    # Resolve the loop source via its cached shape — simple variable
    # sources skip _convert_vars/_peval entirely on every render.
    my $shape = $self->{_src_shape_cache}{$src_expr}
             // ($self->{_src_shape_cache}{$src_expr} = $self->_shape_of($src_expr));

    # Hot paths inlined; everything else delegates to _eval_shape.
    my $src;
    my $skind = $shape->[0];
    if ($skind == 1) {
        my ($neg, $key) = @{$shape}[1, 2];
        my $v = $tv->{$key};
        $src = defined $v ? ($neg ? !$v : $v) : $self->_eval_shape($shape);
    } elsif ($skind == 3) {
        $src = $shape->[1];
    } else {
        $src = $self->_eval_shape($shape);
    }

    if (!defined $src) {
        $src = [];
    } else {
        my $r = ref $src;
        if ($r ne 'ARRAY' && $r ne 'HASH') { $src = [$src] }
    }

    # Save only the keys we'll modify — O(k) where k <= 5, vs O(n) for
    # copying the entire tpl_vars/__S hashes. Big win for nested foreach.
    my $tpl_keys = $plan->{tpl_keys};
    my $ks_keys  = $plan->{ks_keys};

    my (@tpl_exists, @tpl_vals, @ks_exists, @ks_vals);

    if (@$tpl_keys) {
        foreach my $k (@$tpl_keys) {
            push @tpl_exists, exists $tv->{$k};
            push @tpl_vals,   $tv->{$k};
        }
    }

    if (@$ks_keys) {
        foreach my $k (@$ks_keys) {
            push @ks_exists, exists $ks->{$k};
            push @ks_vals,   $ks->{$k};
        }
    }

    my $ret;
    if ($plan->{sub}) {
        $ret = $plan->{sub}->($self, $tv, $ks, $src, $plan);
    } else {
        $ret = $self->_foreach_render($plan, $src, $tv, $ks);
    }

    # Restore only the keys we modified
    foreach my $i (0 .. $#$tpl_keys) {
        if ($tpl_exists[$i]) {
            $self->{tpl_vars}{$tpl_keys->[$i]} = $tpl_vals[$i];
        } else {
            delete $self->{tpl_vars}{$tpl_keys->[$i]};
        }
    }

    if ($plan->{need_eval}) {
        foreach my $i (0 .. $#$ks_keys) {
            if ($ks_exists[$i]) {
                $self->{__S}{$ks_keys->[$i]} = $ks_vals[$i];
            } else {
                delete $self->{__S}{$ks_keys->[$i]};
            }
        }
    }

    return $ret;
}

# Build (and cache) the plan for one {foreach} loop.  A plan holds the
# tokenized payload, the flags that decide which loop variables have to
# be published to tpl_vars/__S, the list of keys to save and restore
# around the loop, and a compiled renderer for the loop body.
sub _foreach_plan {
    my $self = shift;
    my $okey = shift;
    my $oval = shift;
    my $raw  = shift;

    my $ckey = defined $oval ? $okey . "\x00" . $oval : $okey;
    my $slot = $self->{_foreach_plans}{$ckey};
    my $plan = $slot ? $slot->{$raw} : undef;
    return $plan if $plan;

    my $payload = $self->ltrim_one($raw, "\n");
    my $blocks  = $self->_get_blocks_ref($payload);

    # Simple variable/text loops do not execute expressions, so __S does not
    # need to be updated for every item. This is especially useful for nested
    # and large loops. (Literals never reference variables either.)
    #
    # Additionally, per-iteration tpl_vars writes for the loop variables can
    # be skipped entirely when no block can read them through tpl_vars:
    # that requires every block to be text/literal/simple-var, with no
    # dotted simple var rooted at the loop variable (array_dive would read
    # tpl_vars). Simple vars naming the loop variable are served directly
    # from the current item in the dispatch below.
    my $need_eval      = 0;
    my $skip_key_write = 1;
    my $skip_val_write = 1;

    foreach my $b (@$blocks) {
        my $t = $b->[2];

        if ($t != 0 && $t != 1 && $t != 6 && $t != -1) {
            $need_eval      = 1;
            $skip_key_write = 0;
            $skip_val_write = 0;
        } elsif ($t == 1 && $b->[4]) {
            my $var  = $b->[3];
            my $d    = index($var, '.');
            my $root;

            if ($d < 0) {
                $root = $var;
            } else {
                $root = substr($var, 0, $d);
            }

            if ($root eq $okey)                  { $skip_key_write = 0 }
            if (defined $oval && $root eq $oval) { $skip_val_write = 0 }
        }
    }

    my $pfx = $self->{var_prefix};

    my $need_first = index($payload, '__FOREACH_FIRST') >= 0;
    my $need_last  = index($payload, '__FOREACH_LAST')  >= 0;
    my $need_index = index($payload, '__FOREACH_INDEX') >= 0;

    my @tpl_keys;
    push @tpl_keys, $okey if !$skip_key_write;
    push @tpl_keys, $oval if defined $oval && !$skip_val_write;
    push @tpl_keys, '__FOREACH_FIRST' if $need_first;
    push @tpl_keys, '__FOREACH_LAST'  if $need_last;
    push @tpl_keys, '__FOREACH_INDEX' if $need_index;

    my @ks_keys;
    if ($need_eval) {
        push @ks_keys, "${pfx}_$okey";
        push @ks_keys, "${pfx}_$oval" if defined $oval;
        push @ks_keys, "${pfx}__FOREACH_FIRST" if $need_first;
        push @ks_keys, "${pfx}__FOREACH_LAST"  if $need_last;
        push @ks_keys, "${pfx}__FOREACH_INDEX" if $need_index;
    }

    $plan = {
        blocks     => $blocks,
        okey       => $okey,
        oval       => $oval,
        need_eval  => $need_eval,
        write_key  => (!$skip_key_write) ? 1 : 0,
        write_val  => (defined $oval && !$skip_val_write) ? 1 : 0,
        need_first => $need_first,
        need_last  => $need_last,
        need_index => $need_index,
        okey_ks    => "${pfx}_$okey",
        oval_ks    => defined $oval ? "${pfx}_$oval" : undef,
        first_ks   => "${pfx}__FOREACH_FIRST",
        last_ks    => "${pfx}__FOREACH_LAST",
        index_ks   => "${pfx}__FOREACH_INDEX",
        tpl_keys   => \@tpl_keys,
        ks_keys    => \@ks_keys,
        gen_seq    => 0,   # counter used to name temporaries in generated code
        nested     => [],  # plans for nested loops found in the body
    };

    # Compile a specialized renderer for the loop body.  Returns undef
    # if the generated source fails to compile, in which case the
    # interpreter in _foreach_render() is used instead.
    $plan->{sub} = $self->_compile_foreach($plan);

    $self->{_foreach_plans}{$ckey}{$raw} = $plan;
    return $plan;
}

# Quote a string so it can be embedded in generated Perl source.
sub _perl_quote {
    my $s = shift;
    $s = '' if !defined $s;
    $s =~ s/\\/\\\\/g;
    $s =~ s/'/\\'/g;
    return "'" . $s . "'";
}

# Compile the {foreach} body into a dedicated Perl sub.  The generated
# code inlines literal text and plain variable references, and delegates
# everything else (if/foreach/modifier/expression/include blocks) back to
# the regular block handlers.  The result is a tight loop with no
# per-iteration type dispatch, no repeated hash lookups and no string
# comparisons on the block type.
sub _compile_foreach {
    my $self = shift;
    my $plan = shift;

    my $blocks = $plan->{blocks};
    my $okey   = $plan->{okey};
    my $oval   = $plan->{oval};

    my $body = $self->_gen_body($plan, $blocks);

    my $book = $self->_compile_foreach_bookkeeping($plan);

    my $code = "sub {\n";
    $code .= "no warnings 'numeric';\n";
    $code .= "my (\$self, \$tv, \$ks, \$src, \$pl) = \@_;\n";
    $code .= "my \$ret = '';\n";
    $code .= "my \$ae = \$self->{auto_escape};\n";

    # Hash source: iterate the sorted key list
    $code .= "if (ref(\$src) eq 'HASH') {\n";
    $code .= "my \@kk = sort keys %\$src;\n";
    $code .= "my \$last = \$#kk;\n";
    $code .= "for my \$i (0 .. \$last) {\n";
    $code .= "my \$v_key = " . (defined $oval ? "\$kk[\$i]" : "\$src->{\$kk[\$i]}") . ";\n";
    $code .= "my \$v_val = " . (defined $oval ? "\$src->{\$kk[\$i]}" : "undef") . ";\n";
    $code .= $book;
    $code .= $body;
    $code .= "}\n";
    $code .= "} else {\n";

    # Array source
    $code .= "my \$last = \$#\$src;\n";
    $code .= "for my \$i (0 .. \$last) {\n";
    $code .= "my \$v_key = " . (defined $oval ? "\$i" : "\$src->[\$i]") . ";\n";
    $code .= "my \$v_val = " . (defined $oval ? "\$src->[\$i]" : "undef") . ";\n";
    $code .= $book;
    $code .= $body;
    $code .= "}\n";
    $code .= "}\n";

    $code .= "return \$ret;\n";
    $code .= "}\n";

    my $sub;
    {
        # local $@ keeps a compilation failure from leaking into the
        # caller's error handling.
        local $@;
        $sub = eval $code;
    }

    return $sub;
}

# Generate the Perl source for a list of template blocks.  Literal text
# and plain variable references are inlined; everything else is delegated
# to the regular block handlers.  {if} blocks whose conditions can be
# evaluated without eval() are inlined as well, which removes a method
# call, a rule lookup and a block dispatch from every iteration.
sub _gen_body {
    my ($self, $plan, $blocks) = @_;

    my $okey = $plan->{okey};
    my $oval = $plan->{oval};
    my $code = '';

    foreach my $b (@$blocks) {
        my $t = $b->[2];

        if ($t == 0) {
            $code .= '$ret .= ' . _perl_quote($b->[0]) . ";\n";

        } elsif ($t == 1) {
            my $name = $b->[3];
            my $expr;

            if ($b->[4]) {
                # Dotted path — resolved through array_dive()
                $expr = '$self->array_dive(' . _perl_quote($name) . ', $tv)';
            } elsif ($name eq $okey) {
                $expr = '$v_key';
            } elsif (defined $oval && $name eq $oval) {
                $expr = '$v_val';
            } else {
                $expr = '$tv->{' . _perl_quote($name) . '}';
            }

            $code .= sprintf($VAL_TMPL, $expr) . "\n";

        } elsif ($t == 3) {
            my $inline = $self->_gen_if_inline($plan, $b);
            if (defined $inline) {
                $code .= $inline;
            } else {
                $code .= '$self->{char_pos} = ' . $b->[1]
                      . '; $ret .= $self->_if_block(' . _perl_quote($b->[0]) . ");\n";
            }

        } elsif ($t == 4) {
            # A nested loop gets its own plan, built once and handed to
            # the renderer directly so that no lookup is needed at
            # render time.
            my $nested = $self->_foreach_plan($b->[4], $b->[5], $b->[6]);
            my $nidx   = scalar @{$plan->{nested}};
            push @{$plan->{nested}}, $nested;

            $code .= '$self->{char_pos} = ' . $b->[1]
                  . '; $ret .= $self->_foreach_block('
                  . CORE::join(', ', _perl_quote($b->[3]), _perl_quote($b->[4]),
                               (defined $b->[5] ? _perl_quote($b->[5]) : 'undef'),
                               _perl_quote($b->[6]), '$pl->{nested}[' . $nidx . ']')
                  . ");\n";

        } elsif ($t == 2) {
            $code .= '$self->{char_pos} = ' . $b->[1]
                  . '; $ret .= $self->_variable_block(' . _perl_quote($b->[3]) . ");\n";

        } elsif ($t == 6) {
            $code .= '$ret .= ' . _perl_quote($b->[3]) . ";\n";

        } elsif ($t == 7) {
            $code .= '$self->{char_pos} = ' . $b->[1]
                  . '; $ret .= $self->_expression_block('
                  . _perl_quote($b->[0]) . ', ' . _perl_quote($b->[3]) . ");\n";

        } elsif ($t == 5) {
            $code .= '$self->{char_pos} = ' . $b->[1]
                  . '; $ret .= $self->_include_block(' . _perl_quote($b->[0]) . ");\n";

        } elsif ($t != -1) {
            $code .= '$ret .= $self->_process_block(' . _perl_quote($b->[0])
                  . ', ' . $b->[1] . ");\n";
        }
    }

    return $code;
}

# Try to build an inline {if} block.  Returns the generated source, or
# undef when the block cannot be inlined (in which case the caller falls
# back to the regular _if_block() handler).
sub _gen_if_inline {
    my ($self, $plan, $b) = @_;

    my $str = $b->[0];

    my $rules;
    {
        # A malformed block raises an error here; fall back to the
        # regular handler so the error is reported at the usual time.
        local $@;
        $rules = eval { $self->_build_if_rules($str) };
        return undef if !$rules || !@$rules;
    }

    my $multi = (@$rules > 1) ? 1 : 0;
    my $flag  = '$m' . $plan->{gen_seq}++;
    my @r;

    foreach my $rule (@$rules) {
        my $shape = $rule->[2];
        my $kind  = $shape->[0];

        my $cond;      # the condition to test
        my $guard;     # undef when the fast path is always available
        my $pre;       # statements evaluated before the condition
        my $tmp = '$cv' . $plan->{gen_seq}++;

        if ($kind == 2) {
            # [2, $key, $opc, $right, $numeric] — compare against tpl_vars
            my ($key, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4];
            $cond = $self->_gen_cmp('$tv->{' . _perl_quote($key) . '}',
                                    $opc, $right, $numeric);

        } elsif ($kind == 3) {
            # Constant condition
            $cond = _perl_quote($shape->[1]);

        } elsif ($kind == 1) {
            # [1, $neg, $key, $converted] — a plain variable reference.
            # The key must exist, otherwise the regular handler is used
            # so that the eval() fallback keeps working.
            my ($neg, $key) = @{$shape}[1, 2];
            $pre   = "my $tmp = \$tv->{" . _perl_quote($key) . "};\n";
            $guard = 'exists $tv->{' . _perl_quote($key) . '}';
            $cond  = $neg ? "!$tmp" : $tmp;

        } elsif ($kind == 4) {
            # [4, $root, $sub, $opc, $right, $numeric, $converted] — a
            # comparison against a dotted path held in the __S hash.
            my ($root, $sub, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4, 5];
            $pre   = "my $tmp = \$ks->{" . _perl_quote($self->{_prefix} . $root) . "};\n";
            $guard = "ref $tmp eq 'HASH'";
            $cond  = $self->_gen_cmp($tmp . '->{' . _perl_quote($sub) . '}',
                                     $opc, $right, $numeric);

        } else {
            # Needs eval() — cannot be inlined.
            return undef;
        }

        # The payload of the rule
        my $payload = $rule->[1];
        my $pblocks;
        {
            local $@;
            $pblocks = eval { $self->_get_blocks_ref($payload) };
            return undef if !$pblocks;
        }

        my $pcode = $self->_gen_body($plan, $pblocks);

        push @r, {
            cond  => $cond,
            guard => $guard,
            pre   => $pre,
            code  => $pcode,
        };
    }

    # The regular handler takes over whenever the fast path for a rule
    # is not available.  It re-evaluates the whole block, so it is only
    # reached in situations that cannot be evaluated inline.
    my $fb = '$self->{char_pos} = ' . $b->[1]
           . '; $ret .= $self->_if_block(' . _perl_quote($str) . ');';

    my $code = '';
    $code .= "my $flag = 0;\n" if $multi;

    foreach my $r (@r) {
        my $set = $multi ? "$flag = 1; " : '';

        if (defined $r->{guard}) {
            $code .= $r->{pre};
            $code .= 'if (' . $r->{guard} . ") {\n";
            $code .= "if ($r->{cond}) { $set" . $r->{code} . "}\n";
            $code .= "} else {\n";
            $code .= $set . $fb . "\n";
            $code .= "}\n";
        } else {
            my $guard = $multi ? "!" . $flag . " && " : '';
            $code .= "if ($guard$r->{cond}) { $set" . $r->{code} . "}\n";
        }
    }

    return $code;
}

# Build the Perl source for a comparison.
sub _gen_cmp {
    my ($self, $left, $opc, $right, $numeric) = @_;

    return $left . ' ' . $OP_STR[$opc] . ' ' . ($numeric ? $right : _perl_quote($right));
}

# Generate the per-iteration bookkeeping code for a compiled foreach:
# the __FOREACH_* flags and the publication of the loop variables to
# tpl_vars and __S.
sub _compile_foreach_bookkeeping {
    my $self = shift;
    my $plan = shift;

    my $code = '';

    if ($plan->{need_first}) {
        $code .= "my \$fv = (\$i == 0) ? 1 : 0;\n";
        $code .= "\$tv->{'__FOREACH_FIRST'} = \$fv;\n";
        $code .= "\$ks->{" . _perl_quote($plan->{first_ks}) . "} = \$fv;\n"
              if $plan->{need_eval};
    }

    if ($plan->{need_last}) {
        $code .= "my \$lv = (\$i == \$last) ? 1 : 0;\n";
        $code .= "\$tv->{'__FOREACH_LAST'} = \$lv;\n";
        $code .= "\$ks->{" . _perl_quote($plan->{last_ks}) . "} = \$lv;\n"
              if $plan->{need_eval};
    }

    if ($plan->{need_index}) {
        $code .= "\$tv->{'__FOREACH_INDEX'} = \$i;\n";
        $code .= "\$ks->{" . _perl_quote($plan->{index_ks}) . "} = \$i;\n"
              if $plan->{need_eval};
    }

    if ($plan->{write_key}) {
        $code .= "\$tv->{" . _perl_quote($plan->{okey}) . "} = \$v_key;\n";
    }

    if ($plan->{write_val}) {
        $code .= "\$tv->{" . _perl_quote($plan->{oval}) . "} = \$v_val;\n";
    }

    if ($plan->{need_eval}) {
        $code .= "\$ks->{" . _perl_quote($plan->{okey_ks}) . "} = \$v_key;\n";
        $code .= "\$ks->{" . _perl_quote($plan->{oval_ks}) . "} = \$v_val;\n"
              if defined $plan->{oval_ks};
    }

    return $code;
}

# Interpreter fallback used when the compiled renderer could not be
# built.  Semantically identical to the compiled path.
sub _foreach_render {
    my $self = shift;
    my $plan = shift;
    my $src  = shift;
    my $tv   = shift;
    my $ks   = shift;

    my $blocks      = $plan->{blocks};
    my $okey        = $plan->{okey};
    my $oval        = $plan->{oval};
    my $auto_escape = $self->{auto_escape};
    my $ret         = '';

    my @items;

    if (ref $src eq 'HASH') {
        my @keys = sort keys %$src;
        for my $i (0 .. $#keys) {
            my $k = $keys[$i];
            push @items, [ (defined $oval ? $k : $src->{$k}),
                           (defined $oval ? $src->{$k} : undef) ];
        }
    } else {
        for my $i (0 .. $#$src) {
            push @items, [ (defined $oval ? $i : $src->[$i]),
                           (defined $oval ? $src->[$i] : undef) ];
        }
    }

    my $last = $#items;

    for my $i (0 .. $last) {
        my ($v_key, $v_val) = @{$items[$i]};

        if ($plan->{need_first}) {
            my $v = ($i == 0) ? 1 : 0;
            $tv->{__FOREACH_FIRST} = $v;
            $ks->{$plan->{first_ks}} = $v if $plan->{need_eval};
        }
        if ($plan->{need_last}) {
            my $v = ($i == $last) ? 1 : 0;
            $tv->{__FOREACH_LAST} = $v;
            $ks->{$plan->{last_ks}} = $v if $plan->{need_eval};
        }
        if ($plan->{need_index}) {
            $tv->{__FOREACH_INDEX} = $i;
            $ks->{$plan->{index_ks}} = $i if $plan->{need_eval};
        }

        $tv->{$okey} = $v_key if $plan->{write_key};
        $tv->{$oval} = $v_val if $plan->{write_val};
        $ks->{$plan->{okey_ks}} = $v_key if $plan->{need_eval};
        $ks->{$plan->{oval_ks}} = $v_val if $plan->{need_eval} && defined $plan->{oval_ks};

        foreach my $b (@$blocks) {
            my $type = $b->[2];

            if ($type == 0) {
                $ret .= $b->[0];
            } elsif ($type == 1) {
                my $val;
                if ($b->[4]) {
                    $val = $self->array_dive($b->[3], $tv);
                } elsif ($b->[3] eq $okey) {
                    $val = $v_key;
                } elsif (defined $oval && $b->[3] eq $oval) {
                    $val = $v_val;
                } else {
                    $val = $tv->{$b->[3]};
                }

                my $r = ref $val;
                if ($r eq '') {
                    $ret .= ($auto_escape ? escape($val) : $val) if defined $val;
                } elsif ($r eq 'ARRAY') {
                    $ret .= 'ARRAY';
                } elsif ($r eq 'HASH') {
                    $ret .= 'HASH';
                } else {
                    $ret .= $val;
                }
            } elsif ($type == 3) {
                $self->{char_pos} = $b->[1];
                $ret .= $self->_if_block($b->[0]);
            } elsif ($type == 4) {
                $self->{char_pos} = $b->[1];
                $ret .= $self->_foreach_block($b->[3], $b->[4], $b->[5], $b->[6]);
            } elsif ($type == 2) {
                $self->{char_pos} = $b->[1];
                $ret .= $self->_variable_block($b->[3]);
            } elsif ($type == 6) {
                $ret .= $b->[3];
            } elsif ($type == 7) {
                $self->{char_pos} = $b->[1];
                $ret .= $self->_expression_block($b->[0], $b->[3]);
            } elsif ($type == 5) {
                $self->{char_pos} = $b->[1];
                $ret .= $self->_include_block($b->[0]);
            } elsif ($type != -1) {
                $ret .= $self->_process_block($b->[0], $b->[1]);
            }
        }
    }

    return $ret;
}
sub _include_block {
    my $self = shift;
    my $str  = shift;

    my $save    = { %{$self->{tpl_vars}} };
    my $save_S  = { %{$self->{__S}} };
    my $inc_tpl = $self->_extract_include_file($str);

    if ($self->{perl_file_dir}) {
        $inc_tpl = $self->{perl_file_dir} . "/$inc_tpl";
    }

    while ($str =~ m/(\w+)=(['"](.+?)['"])/g) {
        my $key = $1;
        my $val = $2;

        if ($key eq 'file') { next }

        $val      = $self->_convert_vars($val);
        my ($res) = $self->_peval($val);

        if (defined $res) {
            $self->assign($key => $res);
        } else {
            $self->assign($key => $val);
        }
    }

    if (!-f $inc_tpl || !-r $inc_tpl) {
        $self->{inc_tpl_file} = undef;
        my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
        $self->_error_out("Unable to load include template `$inc_tpl` in `$file` on line #$line", 18485);
    }

    # Slurp up the TPL content
    local $/;
    open my $fh, '<', $inc_tpl or $self->_error_out("Cannot open `$inc_tpl`: $!", 63579);
    my $content = <$fh>;
    close $fh;

    my @blocks = $self->_get_blocks($content);
    my $r      = $self->_process_blocks(\@blocks);

    $self->{tpl_vars}      = $save;
    $self->{__S}           = $save_S;
    $self->{inc_tpl_file}  = undef;

    return $r;
}

sub _expression_block {
    my $self  = shift;
    my $str   = shift;
    my $inner = shift;

    if ($str !~ /["\d\$\(]/) {
        my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
        $self->_error_out("Unknown block type `$str` in `$file` on line #$line", 73467);
    }

    my $after = $self->_convert_vars($inner);
    my ($ret, $err) = $self->_peval($after);

    my $valid;
    if (defined $ret && (!ref $ret || ref $ret eq '')) {
        $valid = 1;
    } else {
        $valid = 0;
    }

    if ($err || !$valid) {
        my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
        $self->_error_out("Unknown tag `$str` in `$file` on line #$line", 18933);
    }

    return $ret;
}

# -------------------------------------------------------------------
# Variable / eval engine
# -------------------------------------------------------------------

sub _convert_vars {
    my $self = shift;
    my $str  = shift // '';
    if (index($str, '$') < 0) { return $str }

    # Check conversion cache — avoids re-running regex substitutions on
    # the same expression (e.g. an {if} condition inside a {foreach} loop)
    if (exists $self->{_convert_cache}{$str}) {
        return $self->{_convert_cache}{$str};
    }

    my $orig = $str;

    # Step 1: $var.key -> $__S->{sluz_pfx_var}->{key}
    $str =~ s/(\$\w[\w\.]*)/ $self->_dot_to_bracket_cb($1) /ge;

    # Step 2: $__S->{...}["key"] -> $__S->{...}->{key} (PHP bracket syntax)
    if (index($str, '[') >= 0) {
        $str =~ s/(\$__S(?:->\{[^}]+\})+)\[(["'])([^\]]+?)\2\]/$1 . '->{' . $3 . '}'/ge;
    }

    $self->{_convert_cache}{$orig} = $str;
    return $str;
}

sub _dot_to_bracket_cb {
    my $self  = shift;
    my $match = shift;
    my @parts = split /\./, $match;
    my $first = shift @parts;
    my $var   = substr($first, 1);
    my $res   = "\$__S->\{$self->{var_prefix}_$var\}";

    foreach my $p (@parts) {
        if ($p =~ /^\d+$/) {
            $res .= "->[$p]";
        } else {
            $res .= "->{$p}";
        }
    }
    return $res;
}

# Classify a converted expression string into a shape tuple:
#   [3, literal] | [1, $neg, $key, $conv] | [2, $key, $opc, $right, $numeric]
#   | [0, $conv] (needs eval)
# Shapes are cached per converted string; values are always looked up
# live from tpl_vars by _eval_shape/_peval, so only the classification
# regexes are skipped on repeat calls.
sub _classify {
    my $self = shift;
    my $conv = shift // '';

    my $cached = $self->{_classify_cache}{$conv};
    return $cached if $cached;

    my $shape;
    if ($conv =~ /^-?\d+(?:\.\d+)?$/) {
        $shape = [3, $conv];
    } elsif (!length $conv) {
        $shape = [0, $conv];

    # Fast path for the common loop condition {$item eq "value"}. The
    # expression shape is stable across iterations; only the variable value
    # changes, so avoid invoking Perl eval for every item.
    } elsif ($conv =~ /^\$__S->\{sluz_pfx_(\w+)\}\s*(==|!=|eq|ne|>=|<=|>|<)\s*(?:"([^"]*)"|'([^']*)'|(-?\d+(?:\.\d+)?))$/) {
        my ($key, $op, $dquote, $squote, $number) = ($1, $2, $3, $4, $5);
        my $literal = defined $number ? $number
            : (defined $dquote ? $dquote : $squote);
        my $numeric = ($op ne 'eq' && $op ne 'ne');
        $shape = [2, $key, $OP_CODE{$op}, $literal, $numeric];
    } else {
        my $first = ord($conv);
        my $last  = ord(substr($conv, -1));

        if ($first == 39 && $last == 39) {
            my $tmp = substr($conv, 1, length($conv) - 2);
            if (index($tmp, "'") < 0) {
                $shape = [3, $tmp];
            }
        } elsif ($first == 34 && $last == 34) {
            my $tmp = substr($conv, 1, length($conv) - 2);
            if (index($tmp, '$') < 0 && index($tmp, '"') < 0) {
                $shape = [3, $tmp];
            }
        }

        if (!$shape) {
            if ($conv =~ /^(!?)\$__S->\{sluz_pfx_(\w+)\}$/) {
                $shape = [1, $1, $2, $conv];
            } elsif ($conv =~ /^(!?)(\w+)$/) {
                $shape = [1, $1, $2, $conv];
            } else {
                $shape = [0, $conv];
            }
        }
    }

    $self->{_classify_cache}{$conv} = $shape;
    return $shape;
}

# Modifier params must be quoted, numeric, or variable references.
# A bare word such as |join_comma:abc is rejected (#31558) instead of
# silently becoming undef.
sub _check_mod_params {
    my ($self, $func, $param_str) = @_;

    foreach my $p (split $self->{_comma_re}, $param_str) {
        $p =~ s/^\s+|\s+$//g;
        next if !length $p;
        next if $p =~ /^"[^"]*"$/s;
        next if $p =~ /^'[^']*'$/s;
        next if $p =~ /^-?\d+(?:\.\d+)?$/;
        next if index($p, '$') >= 0;

        my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
        $self->_error_out("Unquoted function parameter `$p` in `$func` in `$file` on line #$line", 31558);
    }
    return;
}

# Classify a raw expression into a cached shape tuple so hot paths can
# resolve it without calling _peval. Classification is pure (regex +
# tpl_vars lookups only), so it is safe to run at cache-build time.
# Returns: [3, literal] | [1, $neg, $key, converted] | [2, $key, $opc, $right, $numeric]
#          [4, $root, $sub, $opc, $right, $numeric, converted] | [0, converted]
# The var shape keeps the converted string because a missing key must
# fall back to _peval (e.g. !$missing_var is true via eval, not undef).
sub _shape_of {
    my $self = shift;
    my $raw  = shift // '';

    my $conv = (index($raw, '$') < 0) ? $raw : $self->_convert_vars($raw);

    # A comparison against a dotted path ($x.key eq "value") is common
    # inside loops.  Recognise it here so the condition can be evaluated
    # with a plain hash lookup instead of a compiled eval sub.
    if ($conv =~ $self->{_re_cmp_dotted}) {
        my ($root, $sub, $op, $dquote, $squote, $number) = ($1, $2, $3, $4, $5, $6);
        my $literal = defined $number ? $number
            : (defined $dquote ? $dquote : $squote);
        my $numeric = ($op ne 'eq' && $op ne 'ne');

        return [4, $root, $sub, $OP_CODE{$op}, $literal, $numeric, $conv];
    }

    return $self->_classify($conv);
}

# Evaluate a shape tuple against the live tpl_vars. Mirrors the
# _classify/_peval semantics exactly.
sub _eval_shape {
    my $self  = shift;
    my $shape = shift;
    my $tv    = $self->{tpl_vars};

    my $kind = $shape->[0];
    if ($kind == 1) {
        my ($neg, $key) = @{$shape}[1, 2];
        my $v = $tv->{$key};
        if (defined $v) {
            return $neg ? !$v : $v;
        }
        if (exists $tv->{$key}) {
            return $neg ? 1 : undef;
        }
        my ($ret) = $self->_peval($shape->[3]);
        return $ret;
    }

    if ($kind == 2) {
        my ($key, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4];
        return $self->_cmp_apply($opc, $tv->{$key}, $right, $numeric);
    }

    if ($kind == 3) {
        return $shape->[1];
    }

    if ($kind == 4) {
        my ($root, $sub, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4, 5];
        my $h = $self->{__S}{$self->{_prefix} . $root};
        if (ref $h eq 'HASH') {
            return $self->_cmp_apply($opc, $h->{$sub}, $right, $numeric);
        }
        my ($ret) = $self->_peval($shape->[6]);
        return $ret;
    }

    my ($ret) = $self->_peval($shape->[1]);

    return $ret;
}

# Apply a comparison operator.  The operator is passed as a small
# integer code so the hot paths avoid repeated string comparisons.
sub _cmp_apply {
    my ($self, $opc, $left, $right, $numeric) = @_;

    no warnings;

    if ($numeric) {
        if    ($opc == 2) { return $left == $right }
        elsif ($opc == 3) { return $left != $right }
        elsif ($opc == 4) { return $left >  $right }
        elsif ($opc == 5) { return $left <  $right }
        elsif ($opc == 6) { return $left >= $right }
        else              { return $left <= $right }
    }

    if ($opc == 0) { return $left eq $right }

    return $left ne $right;
}

sub _peval {
    my $self = shift;
    my $str  = shift // '';

    if (index($str, '===') >= 0) {
        $str =~ s/===/==/g;
    }

    # Fast path: literals, plain variable references and comparisons
    # against a literal resolve without eval. A missing variable (or an
    # existing-but-undef unnegated one) falls through to eval below,
    # preserving the historical semantics (e.g. !$missing_var is true).
    my $shape = $self->_classify($str);
    my $kind  = $shape->[0];
    if ($kind == 3) {
        return ($shape->[1], 0);
    } elsif ($kind == 2) {
        my ($key, $opc, $right, $numeric) = @{$shape}[1, 2, 3, 4];
        return ($self->_cmp_apply($opc, $self->{tpl_vars}{$key}, $right, $numeric), 0);
    } elsif ($kind == 1) {
        my ($neg, $key) = @{$shape}[1, 2];
        if (exists $self->{tpl_vars}{$key}) {
            my $v = $self->{tpl_vars}{$key};
            if (defined $v) {
                return ($neg ? !$v : $v, 0);
            } elsif ($neg) {
                return (1, 0);
            }
        }
    }

    # Use the persistent $__S hash (maintained by assign/foreach) instead
    # of rebuilding it from tpl_vars on every call
    my $__S = $self->{__S};

    # One cache for compiled subs: entry is [$sub, $verified]. A sub
    # that has succeeded once is "verified" and skips eval/local $SIG
    # overhead (the biggest per-call cost in loops); no warnings in the
    # compiled sub suppresses uninitialized-value warnings.
    my $entry = $self->{_sub_cache}{$str};
    if (!$entry || !defined $entry->[0]) {
        # Compile in main:: first (where user functions live), then Template::Sluz
        my $built = eval "package main; no warnings; sub { my \$__S = \$_[0]; return ($str); }";
        if ($@) {
            $built = eval "no warnings; sub { my \$__S = \$_[0]; return ($str); }";
        }
        $entry = [$built, 0];
        $self->{_sub_cache}{$str} = $entry;
    }

    my ($sub, $verified) = @$entry;
    if ($verified) {
        return ($sub->($__S), 0);
    }

    my $ret;
    if ($sub) {
        local $SIG{__WARN__} = sub {};
        $ret = eval { $sub->($__S) };
        unless ($@) {
            $entry->[1] = 1;
            return ($ret, 0);
        }
        # Compiled sub failed (e.g. function not in main::) — evict and fall through
        delete $self->{_sub_cache}{$str};
    }

    {
        local $SIG{__WARN__} = sub {};
        $ret = eval "no warnings; return ($str);";
        if ($@) {
            $ret = eval "package main; no warnings; return ($str);";
        }
    }

    if ($@) {
        return (undef, -1);
    }

    return ($ret, 0);
}

# -------------------------------------------------------------------
# Error handling
# -------------------------------------------------------------------

sub _error_out {
    my $self    = shift;
    my $msg     = shift;
    my $err_num = shift;

    croak "Template::Sluz error #$err_num: $msg";
}

sub _get_char_location {
    my $self     = shift;
    my $pos      = shift;
    my $tpl_file = shift // '';

    if ($self->{inc_tpl_file}) { $tpl_file = $self->{inc_tpl_file} }

    # Use display file name and line offset when available (e.g. inline DATA templates)
    my $display_file = exists $self->{tpl_file_display} ? $self->{tpl_file_display} : $tpl_file;
    my $line_offset  = exists $self->{tpl_line_offset}  ? $self->{tpl_line_offset}  : 0;

    # Guard: no file context (e.g. parse_string) — skip _get_tpl_content
    # to avoid trying to open the perl_file_dir directory as a template file
    if (!length $tpl_file) { return (-1, -1, $display_file) }

    my $str = $self->_get_tpl_content($tpl_file);
    if ($pos < 0 || !defined $str) { return (-1, -1, $display_file) }

    my $line = 1;
    my $col  = 0;
    for (my $i = 0; $i < length $str; $i++) {
        $col++;
        if (substr($str, $i, 1) eq "\n") {
            $line++;
            $col = 0;
        }
        if ($pos == $i) { return ($line + $line_offset, $col, $display_file) }
    }

    if ($pos == length $str) { return ($line + $line_offset, $col, $display_file) }
    return (-1, -1, $display_file);
}

sub _extract_include_file {
    my $self = shift;
    my $str  = shift;

    if ($str =~ /\s(file=)(['"].+?['"])/) {
        my $xstr = $self->_convert_vars($2);
        my ($ret) = $self->_peval($xstr);
        $self->{inc_tpl_file} = $ret;
        return $ret;
    }

    if ($str =~ /\s(['"].+?['"])/) {
        my $xstr = $self->_convert_vars($1);
        my ($ret) = $self->_peval($xstr);
        $self->{inc_tpl_file} = $ret;
        return $ret;
    }

    my ($line, $col, $file) = $self->_get_char_location($self->{char_pos}, $self->{tpl_file});
    $self->_error_out("Unable to find a file in include block `$str` in `$file` on line #$line", 68493);
}

sub _if_rules_from_tokens {
    my $self = shift;
    my $toks = shift;
    my $num  = scalar @$toks;
    my $nested = 0;

    my $tifc_tag   = $self->{_tag_if_close};
    my $tif_prefix = $self->{open_delim} . 'if';

    # Single pass: a boundary token is an {if}/{elseif}/{else} at nesting
    # depth 1 (the last token is always a boundary). Boundaries delimit
    # the branch payloads; each boundary except the last also supplies
    # the condition for the payload that follows it.
    my $str    = '';
    my @conds;
    my @payloads;
    my $first  = 1;

    foreach my $i (0 .. $num - 1) {
        my $item = $toks->[$i];
        if (index($item, $tif_prefix) == 0) { $nested++ }
        if ($item eq $tifc_tag) { $nested-- }

        my $test = '';
        my $boundary = 0;
        if ($nested == 1) {
            $test     = $self->is_if_token($item);
            $boundary = $test || 0;
            $boundary = 0 if $item eq $tifc_tag;
        }
        $boundary = 1 if $i == $num - 1;

        if ($boundary) {
            push @conds, $test if $i != $num - 1;
            if (!$first) { push @payloads, $str }
            $first = 0;
            $str   = '';
        } else {
            $str .= $item;
        }
    }

    if (@conds != @payloads) {
        $self->_error_out("Error parsing if conditions in '$str'", 95320);
    }

    my @ret;
    foreach my $x (0 .. $#conds) {
        push @ret, [$conds[$x], $payloads[$x]];
    }

    foreach my $rule (@ret) {
        $rule->[1] = $self->ltrim_one($rule->[1], "\n");
    }

    return @ret;
}

1;

__END__

=head1 NAME

Template::Sluz - A minimalistic Perl templating engine with Smarty-like syntax

=head1 SYNOPSIS

File: C<main.pl>

    use Template::Sluz;

    my $s = Template::Sluz->new();

    $s->assign('name', 'Scott');
    $s->assign('array' => ['one', 'two', 'three']);
    $s->assign('hash'  => { color => 'red', age => 39});

    print $s->fetch('template.stpl');

File: C<template.stpl>

    Hello {$name}
    Nums: {foreach $array as $x}{$x} {/foreach}
    Info: {$hash.color} / {$hash.age}

Output:

    Hello Scott
    Nums: one two three
    Info: red / 39

=head1 METHODS

=over 4

=item B<new>

Create a new Template::Sluz instance.

    my $sluz = Template::Sluz->new();

=item B<assign>

Assign template variables.

    $s->assign('name', 'Scott');
    $s->assign('array' => ['one', 'two', 'three']);
    $s->assign('hash'  => { color => 'red', age => 39});
    $s->assign('nums'  => $array_ref);
    $s->assign('data'  => $hash_ref);

=item B<fetch>

Process a template file and return the output.

    $s->fetch('tpls/page.stpl');

=item B<parse_string>

Process a template string directly without a file.

    $s->parse_string('Hello {$name}');

=item B<set_delimiters>

Change the template delimiters from the default C<{> and C<}> to custom
open and close strings.  Both arguments are required, must be non-empty,
must be the same length, must contain no whitespace, and must be different
from each other.  Delimiters may be longer than one character:

    $s->set_delimiters('<', '>');
    print $s->parse_string('Hello <$name>');

    $s->set_delimiters('{%', '%}');
    print $s->parse_string('Hello {%$name%}');

This is useful when template content contains curly braces (e.g., inline
CSS, JavaScript, or JSON) that would otherwise conflict with the default
template syntax.  All subsequent calls to C<fetch>, C<parse_string>, etc.
will use the new delimiters.

=item B<SLUZ_INLINE>

The C<SLUZ_INLINE> constant is exported by default and signals that the
template content is inline in the C<__DATA__> section. C<fetch> uses
C<SLUZ_INLINE> automatically when called with no arguments:

    print $s->fetch(SLUZ_INLINE);          # equivalent to $s->fetch()

=back

=head1 TEMPLATE SYNTAX

=head2 Variables

    {$name}
    {$user.first_name}
    {$items.0}

=head2 Modifiers

    {$name|uc}
    {$name|substr:0,3}
    {$name|lc|ucfirst}
    {$name|escape}

=head2 Default values

    {$name|default:'Unknown'}

=head2 Conditionals

    {if $age > 18}
        Adult
    {elseif $age > 12}
        Teen
    {else}
        Child
    {/if}

=head2 Loops

    {foreach $items as $item}
        {$item}
    {/foreach}

=head2 Includes

    {include file='header.stpl'}
    {include file='header.stpl' title='Home'}

=head2 Literal blocks

    {literal}function foo() { .. } {/literal}

=head2 Comments

    {* This is a comment *}

=head2 Alternate Delimiters

By default the template engine uses C<{> and C<}> as delimiters.  You can
change them to any open and close strings of equal length (with no
whitespace) using C<set_delimiters>:

    $s->set_delimiters('<', '>');

    print $s->parse_string('Hello <$name>');

Multi-character delimiters work too, which leaves C<{> and C<}> free for
use in the template text itself:

    $s->set_delimiters('{%', '%}');

    print $s->parse_string('Hello {%$name%}');

All template syntax works the same way with alternate delimiters:

    <if $age > 18>
        Adult
    <else>
        Not adult
    </if>

    <foreach $items as $item>
        <$item>
    </foreach>

This is useful when your template content contains curly braces that would
conflict with the default delimiters.

=head1 FUNCTIONS AS MODIFIERS

Any Perl built-in or user-defined function can be used as a template
modifier:

    {$name|ucfirst}
    {$items|join:' - '}
    {$text|substr:0,10}

When a function is called as a modifier the template variable is passed first
and then it is followed by the params.

Example: C<{$text|substr:0,10}> would map to the call C<substr($text, 0, 10)>

=head1 SECURITY

Template variables hold untrusted data (form input, database rows, URL
parameters) by default.  The C<{$var}> construct emits the value verbatim,
so a template that renders user data without escaping is vulnerable to
cross-site scripting (XSS).

=head2 Escape modifier

Use the C<|escape> modifier on any variable that may contain
user-supplied data:

    {$comment|escape}

The C<escape> modifier encodes C<&>, C<E<lt>>, C<E<gt>>, C<">, and C<'>
to their HTML entity equivalents.  It can be chained with other modifiers:

    {$comment|trim|escape}
    {$name|uc|escape}

=head2 Auto-escape mode

Enable automatic HTML escaping for all variable output by setting the
C<auto_escape> option on construction:

    my $sluz = Template::Sluz->new(auto_escape => 1);

When enabled, every C<{$var}> expression is automatically HTML-escaped.
Use C<|noescape> to emit raw HTML for a specific variable:

    {$trusted_html|noescape}

Explicit C<|escape> takes priority and prevents double-escaping.
Auto-escape is off by default for backward compatibility.

=head2 Built-in escape functions

=over 4

=item B<escape>

HTML-escape a string for safe output in an HTML context.  Encodes:

    &  => &amp;
    <  => &lt;
    >  => &gt;
    "  => &quot;
    '  => &#x27;

=item B<noescape>

Identity passthrough. Bypasses auto-escaping when C<auto_escape> is
enabled. Does nothing otherwise.

=back

=head1 AUTHOR

Scott Baker - https://www.perturb.org/

=head1 SEE ALSO

L<https://github.com/scottchiefbaker/sluz>

=head1 LICENSE

GPL-3.0-or-later

=cut

# vim: tabstop=4 softtabstop=4 shiftwidth=4 expandtab:

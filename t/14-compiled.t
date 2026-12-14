#!/usr/bin/env perl
use strict;
use warnings;
use 5.016;

use Test::More;
use FindBin;
require "$FindBin::Bin/test_setup.pl";

# -------------------------------------------------------------------
# The {foreach} body is compiled into a specialized renderer the first
# time a template is rendered.  These tests make sure the compiled
# renderer produces exactly the same output as the interpreter that is
# used when compilation is unavailable.
# -------------------------------------------------------------------

# Force the interpreter path for the reference output
my $orig = \&Template::Sluz::_compile_foreach;
{
    no warnings 'redefine';
    no strict 'refs';
    *Template::Sluz::_compile_foreach = sub { return undef };
}

sub interpret {
    my ($s, $tpl) = @_;
    return eval { $s->parse_string($tpl) } || "ERROR: $@";
}

sub compiled {
    my ($s, $tpl) = @_;
    no warnings 'redefine';
    no strict 'refs';
    *Template::Sluz::_compile_foreach = $orig;
    my $out = eval { $s->parse_string($tpl) } || "ERROR: $@";
    *Template::Sluz::_compile_foreach = sub { return undef };
    return $out;
}

my @templates = (
    '{foreach $array as $x}{$x}{/foreach}',
    '{foreach $array as $i => $x}{$i}{$x}{/foreach}',
    '{foreach $members as $m}{$m.first}{/foreach}',
    '{foreach $members as $i => $m}{$i}:{$m.first} {/foreach}',
    '{foreach $subarr.one as $id}{$id}{/foreach}',
    '{foreach $empty as $x}one{/foreach}',
    '{foreach $array as $x}{if $x}{$x}{/if}{/foreach}',
    '{foreach $array as $x}{$x}{if $__FOREACH_FIRST}F{/if}{/foreach}',
    '{foreach $array as $x}{$x}{if $__FOREACH_LAST}L{/if}{/foreach}',
    '{foreach $array as $x}{$__FOREACH_INDEX}:{$x}{/foreach}',
    '{foreach $arrayd as $row}{foreach $row as $c}{$c}{/foreach}-{/foreach}',
    '{foreach $members as $m}{if $m.first eq "Scott"}S{else}O{/if}{/foreach}',
    '{foreach $members as $m}{if $m.first eq "Scott"}S{elseif $m.first eq "Jason"}J{else}O{/if}{/foreach}',
    '{foreach $members as $m}{if $m.first eq "Scott"}{if $m.last eq "Baker"}SB{else}SX{/if}{else}O{/if}{/foreach}',
    '{foreach $members as $m}{$m.first|uc}:{$m.last|uc} {/foreach}',
    '{foreach $array as $x}{$x|count}{/foreach}',
    '{foreach $array as $x}{$x}{/foreach}{$x}',
    '{foreach $array as $x}{foreach $array as $y}{$x}{$y} {/foreach}{/foreach}',
    '{foreach $colors as $k => $v}{$k}={$v} {/foreach}',
    'BEFORE{foreach $empty as $x}{$x}{/foreach}AFTER',
    '{foreach $array as $x}{* comment *}{$x}{/foreach}',
    '{foreach $array as $x}{literal}{$x}{/literal}{/foreach}',
    '{foreach $array as $x}{include file=\'tpls/extra.stpl\'}{$x|uc} {/foreach}',
    '{foreach $array as $x}{$__FOREACH_INDEX}:{$x} {/foreach}{if $__FOREACH_INDEX}LEAK{else}clean{/if}',
    '{foreach $colors as $k => $v}{$k}={$v} {/foreach}{$k}:{$v}',
    '{foreach $members as $m}{$m.first} {/foreach}{$m}',
    '{foreach $arrayd as $r}{$r};{/foreach}',
    '{foreach $arrayd as $r}{$r|noescape};{/foreach}',
);

foreach my $tpl (@templates) {
    # Fresh instance per mode: sharing one instance would reuse the
    # cached interpreter plan for the "compiled" render.
    my $want = interpret(setup_sluz(), $tpl);
    my $got  = compiled(setup_sluz(), $tpl);
    is($got, $want, "Compiled renderer matches interpreter: $tpl");
}

# -------------------------------------------------------------------
# Compiled renderer honours auto_escape
# -------------------------------------------------------------------
{
    my $esc = Template::Sluz->new(auto_escape => 1);
    $esc->assign(html => '<b>&"x\'</b>');
    $esc->assign(list => ['<a>', '<b>']);

    {
        no warnings 'redefine';
        no strict 'refs';
        *Template::Sluz::_compile_foreach = $orig;
    }

    is($esc->parse_string('{$html}'), '&lt;b&gt;&amp;&quot;x&#x27;&lt;/b&gt;',
        'Auto-escape applies to simple variables');
    is($esc->parse_string('{foreach $list as $l}{$l}{/foreach}'),
       '&lt;a&gt;&lt;b&gt;',
       'Auto-escape applies inside a compiled foreach');
    is($esc->parse_string('{foreach $list as $l}{$l|noescape}{/foreach}'),
       '<a><b>',
       'noescape modifier wins inside a compiled foreach');
}

# -------------------------------------------------------------------
# Other-ref loop elements: stringified, and escaped under
# auto_escape in the compiled renderer exactly as in the
# interpreter (the generated code must not emit them raw).
# -------------------------------------------------------------------
{
    package SluzTestOverObj14 {
        use overload '""' => sub { '<b>&"over</b>' }, fallback => 1;
    }

    my $over = bless {}, 'SluzTestOverObj14';
    my $tpl  = '{foreach $overs as $o}{$o}|{/foreach}';

    for my $ae (0, 1) {
        my $mk = sub {
            my $s = Template::Sluz->new(auto_escape => $ae);
            $s->assign(overs => [$over]);
            return $s;
        };
        is(compiled($mk->(), $tpl), interpret($mk->(), $tpl),
           "Compiled matches interpreter for other-ref elements (auto_escape=$ae)");
    }

    my $s = Template::Sluz->new(auto_escape => 1);
    $s->assign(overs => [$over]);
    {
        no warnings 'redefine';
        no strict 'refs';
        *Template::Sluz::_compile_foreach = $orig;
    }
    is($s->parse_string($tpl), '&lt;b&gt;&amp;&quot;over&lt;/b&gt;|',
       'Compiled renderer escapes other-ref elements under auto_escape');
}

# -------------------------------------------------------------------
# The compiled renderer is reused across renders and stays correct
# when the template variables change between renders.
# -------------------------------------------------------------------
{
    my $s = setup_sluz();

    {
        no warnings 'redefine';
        no strict 'refs';
        *Template::Sluz::_compile_foreach = $orig;
    }

    my $tpl = '{foreach $array as $x}{$x}{/foreach}';
    is($s->parse_string($tpl), 'onetwothree', 'First render of a compiled foreach');

    $s->assign(array => ['a', 'b']);
    is($s->parse_string($tpl), 'ab', 'Re-render picks up new variable values');

    $s->assign(array => []);
    is($s->parse_string($tpl), '', 'Re-render with an empty list');

    $s->assign(array => ['x']);
    is($s->parse_string($tpl), 'x', 'Re-render with a single element');
}

# -------------------------------------------------------------------
# The compiled renderer must not leak warnings that the interpreter
# suppresses (numeric comparisons of non-numeric values, and string
# comparisons against undef/missing values).
# -------------------------------------------------------------------
{
    my $s = setup_sluz();

    {
        no warnings 'redefine';
        no strict 'refs';
        *Template::Sluz::_compile_foreach = $orig;
    }

    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };

    $s->parse_string('{foreach $array as $x}{if $x == 5}five{/if}{/foreach}');
    $s->parse_string('{foreach $members as $m}{if $m.first == "Scott"}S{/if}{/foreach}');
    $s->parse_string('{foreach $members as $m}{if $m.last eq "Baker"}B{/if}{/foreach}');
    $s->parse_string('{foreach $array as $x}{if $null eq "v"}Y{else}{$x}{/if}{/foreach}');
    $s->parse_string('{foreach $members as $m}{if $m.missing eq "v"}Y{else}N{/if}{/foreach}');
    $s->parse_string('{foreach $array as $x}{if $nope.key eq "v"}Y{else}{$x}{/if}{/foreach}');

    is(scalar @warnings, 0, 'Compiled renderer emits no warnings')
        or diag("warnings: @warnings");
}

done_testing();

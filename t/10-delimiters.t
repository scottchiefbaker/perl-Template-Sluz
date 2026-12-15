#!/usr/bin/env perl
use strict;
use warnings;
use 5.016;

use Test::More;
use FindBin;
require "$FindBin::Bin/test_setup.pl";

# -------------------------------------------------------------------
# Test configurable delimiters with '<' and '>'
# -------------------------------------------------------------------

my $sluz = Template::Sluz->new();
$sluz->set_delimiters('<', '>');
$sluz->assign(name => 'World');
$sluz->assign(age  => 42);
$sluz->assign(items => ['apple', 'banana', 'cherry']);
$sluz->assign(colors => {r => 'red', g => 'green', b => 'blue'});
$sluz->{perl_file_dir} = "$FindBin::Bin";

# Delimiters #1 - Variable
sluz_test($sluz, '<$name>', 'World', 'Delimiters #1 - Variable');

# Delimiters #2 - Variable with dot access
$sluz->assign(person => {first => 'Scott', last => 'Baker'});
sluz_test($sluz, '<$person.first>', 'Scott', 'Delimiters #2 - Variable dot access');

# Delimiters #3 - Simple if (true)
sluz_test($sluz, '<if 1>yes</if>', 'yes', 'Delimiters #3 - If true');

# Delimiters #4 - Simple if (false)
sluz_test($sluz, '<if 0>yes</if>', '', 'Delimiters #4 - If false');

# Delimiters #5 - If/else
sluz_test($sluz, '<if 0>yes<else>no</if>', 'no', 'Delimiters #5 - If/else');

# Delimiters #6 - If with variable
sluz_test($sluz, '<if $name eq "World">hello</if>', 'hello', 'Delimiters #6 - If with variable');

# Delimiters #7 - If/elseif/else
sluz_test($sluz, '<if 0>first<elseif 1>second</if>', 'second', 'Delimiters #7 - If/elseif');

# Delimiters #8 - Comment
sluz_test($sluz, 'before<* this is a comment *>after', 'beforeafter', 'Delimiters #8 - Comment');

# Delimiters #9 - Literal
sluz_test($sluz, '<literal><$name></literal>', '<$name>', 'Delimiters #9 - Literal');

# Delimiters #10 - Foreach over array
sluz_test($sluz, '<foreach $items as $item><$item> </foreach>', 'apple banana cherry ', 'Delimiters #10 - Foreach array');

# Delimiters #11 - Foreach over hash
sluz_test($sluz, '<foreach $colors as $key => $val><$key>=<$val> </foreach>', 'b=blue g=green r=red ', 'Delimiters #11 - Foreach hash');

# Delimiters #12 - Expression/function block
sluz_test($sluz, '<count($items)>', '3', 'Delimiters #12 - Expression function');

# Delimiters #13 - Chained modifiers
sluz_test($sluz, '<$name|uc>', 'WORLD', 'Delimiters #13 - Modifier');

# Delimiters #14 - Default modifier on missing var
sluz_test($sluz, '<$nonexistent|default:"N/A">', 'N/A', 'Delimiters #14 - Default modifier');

# Delimiters #15 - Nested if inside foreach
sluz_test($sluz, '<foreach $items as $item><if $item eq "banana">FOUND</if></foreach>', 'FOUND', 'Delimiters #15 - Nested if in foreach');

# Delimiters #16 - Foreach with first/last/index
sluz_test($sluz, '<foreach $items as $item><if $__FOREACH_FIRST>F</if></foreach>', 'F', 'Delimiters #16 - Foreach first');

# Delimiters #17 - Literal with JSON-like content
sluz_test($sluz, '<literal>{"key": "value"}</literal>', '{"key": "value"}', 'Delimiters #17 - Literal JSON');

# Delimiters #18 - Plain text passthrough
sluz_test($sluz, 'Hello World', 'Hello World', 'Delimiters #18 - Plain text');

# Delimiters #19 - Multiple variables
sluz_test($sluz, '<$name> is <$age>', 'World is 42', 'Delimiters #19 - Multiple vars');

# Delimiters #20 - Default modifier
sluz_test($sluz, '<$missing|default:"fallback">', 'fallback', 'Delimiters #20 - Default modifier');

# Ported from PHP AltDelim #9-10 - block counting and unclosed tag with alt delimiters
# (using current delimiters < >)
{
    my @x = $sluz->_get_blocks('<$a><$b><$c>');
    is(scalar @x, 3, 'Delimiters #21 - Block counting with alt delimiters');
}
eval { $sluz->parse_string('<$first') };
like($@, qr/45821/, 'Delimiters #22 - Unclosed tag with alt delimiters');

# Chained modifier with default under alt delimiters
sluz_test($sluz, '<$missing|default:"hi"|uc>', 'HI', 'Delimiters #23 - Default chained with modifier');

# -------------------------------------------------------------------
# Multi-character delimiters '{%' and '%}'
# -------------------------------------------------------------------

my $multi = Template::Sluz->new();
$multi->set_delimiters('{%', '%}');
$multi->assign(name   => 'World');
$multi->assign(age    => 42);
$multi->assign(items  => ['apple', 'banana', 'cherry']);
$multi->assign(colors => {r => 'red', g => 'green', b => 'blue'});
$multi->assign(person => {first => 'Scott', last => 'Baker'});
$multi->{perl_file_dir} = "$FindBin::Bin";

# Multi #1 - Variable
sluz_test($multi, '{%$name%}', 'World', 'Multi #1 - Variable');

# Multi #2 - Variable with dot access
sluz_test($multi, '{%$person.first%}', 'Scott', 'Multi #2 - Variable dot access');

# Multi #3 - Simple if (true)
sluz_test($multi, '{%if 1%}yes{%/if%}', 'yes', 'Multi #3 - If true');

# Multi #4 - Simple if (false)
sluz_test($multi, '{%if 0%}yes{%/if%}', '', 'Multi #4 - If false');

# Multi #5 - If/else
sluz_test($multi, '{%if 0%}yes{%else%}no{%/if%}', 'no', 'Multi #5 - If/else');

# Multi #6 - If/elseif/else (exercises get_tokens splitting)
sluz_test($multi, '{%if 0%}first{%elseif 1%}second{%else%}third{%/if%}', 'second', 'Multi #6 - If/elseif');
sluz_test($multi, '{%if 0%}first{%elseif 0%}second{%else%}third{%/if%}', 'third', 'Multi #6b - If/else fallthrough');

# Multi #7 - Comment
sluz_test($multi, 'before{%* this is a comment *%}after', 'beforeafter', 'Multi #7 - Comment');

# Multi #8 - Nested comment
sluz_test($multi, 'a {%* outer {%* inner *%} still *%} b', 'a  b', 'Multi #8 - Nested comment');

# Multi #9 - Literal with JSON-like content
sluz_test($multi, '{%literal%}{"key": "value"}{%/literal%}', '{"key": "value"}', 'Multi #9 - Literal JSON');

# Multi #10 - Literal containing default-delimiter syntax
sluz_test($multi, '{%literal%}{$name}{%/literal%}', '{$name}', 'Multi #10 - Literal default syntax');

# Multi #11 - Foreach over array
sluz_test($multi, '{%foreach $items as $item%}{%$item%} {%/foreach%}', 'apple banana cherry ', 'Multi #11 - Foreach array');

# Multi #12 - Foreach over hash
sluz_test($multi, '{%foreach $colors as $key => $val%}{%$key%}={%$val%} {%/foreach%}', 'b=blue g=green r=red ', 'Multi #12 - Foreach hash');

# Multi #13 - Expression/function block
sluz_test($multi, '{%count($items)%}', '3', 'Multi #13 - Expression function');

# Multi #14 - Modifiers
sluz_test($multi, '{%$name|uc%}', 'WORLD', 'Multi #14 - Modifier');
sluz_test($multi, '{%$missing|default:"hi"|uc%}', 'HI', 'Multi #14b - Default chained with modifier');

# Multi #15 - Nested if inside foreach
sluz_test($multi, '{%foreach $items as $item%}{%if $item eq "banana"%}FOUND{%/if%}{%/foreach%}', 'FOUND', 'Multi #15 - Nested if in foreach');

# Multi #16 - Multiple variables, text passthrough of braces and bare %
sluz_test($multi, '{%$name%} is {%$age%}', 'World is 42', 'Multi #16 - Multiple vars');
sluz_test($multi, 'js { return 50%; } {%$name%} done', 'js { return 50%; } World done', 'Multi #16b - Braces and percent in text');
sluz_test($multi, '{json} {%$name%}', '{json} World', 'Multi #16c - Text starting with brace');

# Multi #17 - Include with multi-character delimiters
sluz_test($multi, "{%include file='tpls/multi_extra.stpl'%}", 'multi World {braces}', 'Multi #17 - Include');

# Multi #18 - Block counting and unclosed tag with multi-char delimiters
{
    my @x = $multi->_get_blocks('{%$a%}{%$b%}{%$c%}');
    is(scalar @x, 3, 'Multi #18 - Block counting');
}
eval { $multi->parse_string('{%$first') };
like($@, qr/45821/, 'Multi #18b - Unclosed tag');

# Multi #19 - Whitespace hugging either delimiter is still an error
eval { $multi->parse_string('x{% $name%}') };
like($@, qr/50981/, 'Multi #19 - Whitespace after open delimiter');
eval { $multi->parse_string('x{%$name %}') };
like($@, qr/50981/, 'Multi #19b - Whitespace before close delimiter');

# Multi #20 - get_tokens splits on the full multi-char delimiters
{
    my @tok = $multi->get_tokens('a{%$x%}b{%if 1%}c{%/if%}');
    is_deeply(\@tok, ['a', '{%$x%}', 'b', '{%if 1%}', 'c', '{%/if%}'], 'Multi #20 - get_tokens');
}

# Multi #21 - Block-style foreach/if newline handling matches default delimiters
{
    my $def = Template::Sluz->new();
    $def->assign(items => ['a', 'b']);
    $multi->assign(items => ['a', 'b']);

    my $tmpl_def   = join("\n", '{foreach $items as $item}', '{$item}', '{/foreach}', 'end');
    my $tmpl_multi = join("\n", '{%foreach $items as $item%}', '{%$item%}', '{%/foreach%}', 'end');
    is($multi->parse_string($tmpl_multi), $def->parse_string($tmpl_def), 'Multi #21 - Block-style foreach matches default');

    my $if_def   = join("\n", '{if 1}', 'yes', '{/if}', 'end');
    my $if_multi = join("\n", '{%if 1%}', 'yes', '{%/if%}', 'end');
    is($multi->parse_string($if_multi), $def->parse_string($if_def), 'Multi #21b - Block-style if matches default');
}

# Multi #21c - Single-char text next to a multi-char delimiter is plain text
sluz_test($multi, '1 < 2 { x } {%$name%}', '1 < 2 { x } World', 'Multi #21c - Single-char text is not a delimiter');

# Multi #22 - Switching delimiters back restores default parsing (caches cleared)
$multi->set_delimiters('{', '}');
sluz_test($multi, 'Hello {$name}', 'Hello World', 'Multi #22 - Switch back to defaults');

done_testing();

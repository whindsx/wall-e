use v5.20;
use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use Cwd qw(getcwd abs_path);
use JSON::PP qw(encode_json decode_json);
use IO::Socket::INET;
require './wallee';
my $dir = tempdir(CLEANUP=>1);
my $cwd = getcwd();
chdir $dir or die $!;
my $agent = {yes=>1, timeout=>2, max_steps=>4, model=>'test-model', base=>'http://localhost/v1', key=>'fake', instructions=>'Test'};
sub call { my ($name, %args)=@_; return execute($agent,{name=>$name,arguments=>encode_json(\%args)}) }
is(call('write',path=>'a.txt',content=>"hello café\n")->{output}, 'Written', 'write file');
is(call('read',path=>'a.txt')->{output}, "hello café\n", 'read Unicode');
is(call('edit',path=>'a.txt',old=>'hello',new=>'goodbye')->{output}, 'Written', 'edit');
like(call('edit',path=>'a.txt',old=>'missing',new=>'x')->{error}, qr/not found/, 'missing edit fails');
call('write',path=>'a.txt',content=>'xx');
like(call('edit',path=>'a.txt',old=>'x',new=>'y')->{error}, qr/ambiguous/, 'ambiguous edit fails');
like(call('read',path=>'.')->{error}, qr/regular file/, 'reject directory');
# Paged reads: line ranges, and large files in 64 KiB pieces instead of an error.
write_file('lines.txt', join '', map { "line $_\n" } 1..10);
is_deeply(call('read',path=>'lines.txt',offset=>3,limit=>2), {output=>"line 3\nline 4\n", next_offset=>5}, 'offset and limit');
is(call('read',path=>'lines.txt',offset=>9)->{output}, "line 9\nline 10\n", 'offset to end of file');
ok(!exists call('read',path=>'lines.txt',offset=>9)->{next_offset}, 'no next_offset at end of file');
is_deeply(call('read',path=>'lines.txt',offset=>undef,limit=>undef), call('read',path=>'lines.txt'), 'null means whole file');
like(call('read',path=>'lines.txt',offset=>11)->{error}, qr/past the end.*10 lines/, 'offset past end');
like(call('read',path=>'lines.txt',offset=>0)->{error}, qr/at least 1/, 'offset must be positive');
like(call('read',path=>'lines.txt',limit=>'2x')->{error}, qr/whole number/, 'limit must be a number');
write_file('big.txt', join '', map { sprintf "%07d %s\n", $_, 'x' x 92 } 1..1000);
{
    my $first = call('read',path=>'big.txt');
    ok(length($first->{output}) <= 65536 && $first->{output} =~ /\n\z/, 'large file returns whole lines within 64 KiB');
    my $next = $first->{next_offset};
    is($next, 649, 'next_offset continues after the last whole line (648 lines of 101 bytes fit)');
    my $rest = call('read',path=>'big.txt',offset=>$next);
    ok(!exists $rest->{next_offset}, 'second page reaches the end');
    is($first->{output} . $rest->{output}, read_file('big.txt', 1024*1024), 'pages join to the whole file');
}
write_file('long.txt', 'y' x 70000);
like(call('read',path=>'long.txt')->{error}, qr/Line 1 is longer than 64 KiB/, 'single huge line refused');
like(call('nope')->{error}, qr/Unknown/, 'unknown tool fails');
my $res = call('shell',command=>'printf hello; printf error >&2; exit 7');
is($res->{output}, 'helloerror', 'capture stdout and stderr');
is($res->{exit_code}, 7, 'exit status');
$agent->{timeout}=0.1;
is(call('shell',command=>'sleep 10')->{stopped}, 'timeout', 'kill timed out command');
$agent->{timeout}=2;
my $large = call('shell',command=>q{perl -e 'print "x" x 70000'});
ok($large->{truncated}, 'large output truncated');
is(length($large->{output}),65536,'output bounded');
# Noninteractive mutation must never implicitly approve or consume input.
{
    local $agent->{yes}=0;
    open my $empty, '<', '/dev/null' or die $!;
    local *STDIN = $empty;
    my $err = call('write',path=>'denied',content=>'oops')->{error};
    like($err,qr/no terminal.*--yes/,'deny without terminal, saying why');
    unlike($err,qr/User denied/,'no-terminal denial not blamed on the user');
    ok(!-e 'denied','denied action has no effect');
    is($agent->{denied},1,'denial counted');
    delete $agent->{denied};
}
{
    package MockHTTP;
    sub post {
        my ($self,$url,$request)=@_;
        push @{$self->{requests}}, {url=>$url, headers=>$request->{headers}, body=>JSON::PP::decode_json($request->{content})};
        my $output = @{$self->{requests}} == 1
            ? [{type=>'reasoning',id=>'r1',summary=>[],encrypted_content=>'opaque'},
               {type=>'function_call',id=>'f1',call_id=>'c1',name=>'read',arguments=>'{"path":"unicode.txt"}'}]
            : [{type=>'message',role=>'assistant',content=>[{type=>'output_text',text=>'Done'}]}];
        return {success=>1,content=>JSON::PP::encode_json({status=>'completed',output=>$output})};
    }
}
write_file('unicode.txt', 'café');
my $http=bless {requests=>[]}, 'MockHTTP';
$agent->{http}=$http;
my @history;
my $printed='';
{
    open my $capture,'>',\$printed or die $!;
    local *STDOUT=$capture;
    turn($agent,\@history,'read it');
}
is($printed,"Done\n",'agent reaches final answer');
is(scalar @{$http->{requests}},2,'tool loop makes follow-up request');
my $first=$http->{requests}[0]{body};
ok(!$first->{store},'stateless requests');
is_deeply($first->{include},['reasoning.encrypted_content'],'request encrypted reasoning');
is($first->{tools}[0]{type},'function','Responses tool schema');
is_deeply([map { $_->{name} } @{$first->{tools}}],[qw(read write edit shell)],'all tools offered by default');
is_deeply([map { $_->{name} } @{tools(1)}],['read'],'read-only offers only read');
is_deeply($first->{tools}[0]{parameters}{required},[qw(path offset limit)],'strict read schema lists every field');
my $second=$http->{requests}[1]{body};
is($second->{input}[1]{encrypted_content},'opaque','reasoning replayed');
is($second->{input}[3]{call_id},'c1','tool result linked');
is(decode_json(Encode::encode('UTF-8',$second->{input}[3]{output}))->{output},'café','tool Unicode survives nested JSON');
is($http->{requests}[0]{headers}{Authorization},'Bearer fake','key sent as bearer token');
{
    local $agent->{key};
    local $agent->{http}=bless {requests=>[]}, 'MockHTTP';
    open my $sink,'>',\my $ignored or die $!;
    local *STDOUT=$sink;
    turn($agent,[],'no key');
    ok(!exists $agent->{http}{requests}[0]{headers}{Authorization},'no Authorization header without key');
}
{
    local $ENV{WALLEE_API_KEY}='secret-value';
    is(call('shell',command=>'printf "%s" "${WALLEE_API_KEY-unset}"')->{output},'unset','key hidden from shell commands');
}
$agent->{max_steps}=1;
$agent->{http}=bless {requests=>[]}, 'MockHTTP';
eval { turn($agent, [], 'read again') };
like($@,qr/Step limit/,'loop budget enforced');
# Context overflow gets a readable error instead of raw JSON.
like(context_error(encode_json({error=>{code=>400,type=>'exceed_context_size_error',message=>'too big',n_prompt_tokens=>144949,n_ctx=>65536}})),
    qr/outgrew the model's context window \(144949 tokens; the limit is 65536\)\. Changes already made remain/, 'llama.cpp context error');
like(context_error(encode_json({error=>{code=>'context_length_exceeded',message=>"This model's maximum context length is 128000 tokens. However, your messages resulted in 130500 tokens."}})),
    qr/\(130500 tokens; the limit is 128000\)/, 'OpenAI context error');
like(context_error(encode_json({error=>{code=>'context_length_exceeded',message=>'Input too long.'}})), qr/context window\. Changes/, 'context error without numbers');
ok(!defined context_error(encode_json({error=>{code=>'invalid_api_key',message=>'bad key'}})), 'other errors left alone');
ok(!defined context_error('<html>bad gateway</html>'), 'non-JSON errors left alone');
{
    package MockFail;
    sub post { return {success=>'', status=>400, reason=>'Bad Request', content=>JSON::PP::encode_json({error=>{type=>'exceed_context_size_error',n_prompt_tokens=>9,n_ctx=>8}})} }
}
{
    local $agent->{http} = bless {}, 'MockFail';
    eval { turn($agent, [], 'too long') };
    like($@, qr/\A\QThe conversation outgrew the model's context window (9 tokens; the limit is 8)\E/, 'turn dies with the readable message');
}
is(check_base('https://api.example.com/v1/'), 'https://api.example.com/v1', 'HTTPS accepted, slash trimmed');
like((eval { check_base('ftp://gpu-box/v1') }, $@), qr/https:\/\//, 'other schemes refused');
{
    my $warn = '';
    open my $err, '>', \$warn or die $!;
    local *STDERR = $err;
    is(check_base('http://localhost:8080/v1'), 'http://localhost:8080/v1', 'HTTP localhost accepted');
    is($warn, '', 'localhost HTTP does not warn');
    is(check_base('http://gpu-box:8080/v1'), 'http://gpu-box:8080/v1', 'remote HTTP accepted');
    like($warn, qr/cleartext/, 'remote HTTP warns');
    $warn = '';
    check_base('http://localhost.evil.com/v1');
    like($warn, qr/cleartext/, 'localhost prefix is not treated as local');
}
# Terminal Markdown rendering.
sub plain { my $t = render_markdown(@_); $t =~ s/\e\[[0-9;]*m//g; return $t }
is(render_markdown('**hi** `x`'), "\e[1mhi\e[22m \e[36mx\e[39m\n", 'bold and code spans styled');
is(plain("# Title\n- item"), "Title\n• item\n", 'heading marks removed, bullets drawn');
is(plain("`**raw**` and snake_case_name and 2*3*4"), "**raw** and snake_case_name and 2*3*4\n", 'code spans and stray markers untouched');
is(plain("```perl\nmy \$x = '**y**';\n```"), "    my \$x = '**y**';\n", 'fences dropped, code indented verbatim');
is(plain("| A | Bee |\n|---|:---:|\n| long | 1 |"), "A    │ Bee\n─────┼────\nlong │ 1\n", 'table aligned, divider redrawn');
is(plain('See [docs](https://x.y).'), "See docs (https://x.y).\n", 'link shows text and URL');
# Approval prompts: readable, complete on request, and nothing hidden.
is((approval_text('shell', {command=>"cd x &&\nmake"}, 0, 0))[0], "Run shell command:\n  \$ cd x &&\n    make\n", 'shell prompt');
is((approval_text('edit', {path=>'f', old=>'a - b', new=>'a + b'}, 0, 0))[0], "Edit file: f\n  - a - b\n  + a + b\n", 'edit prompt');
is((approval_text('write', {path=>'new.txt', content=>"x\n"}, 0, 0))[0], "Write file: new.txt (new file, 1 line)\n  1 │ x\n", 'write prompt');
{
    my $big = join '', map { "$_\n" } 1..50;
    my ($short, $more) = approval_text('write', {path=>'n', content=>$big}, 0, 0);
    ok($short =~ /… 10 more lines/ && $short !~ /\b41\n/, 'long content truncated with notice');
    is($more, 50, 'total line count returned for the show-all label');
    my ($all, $more_all) = approval_text('write', {path=>'n', content=>$big}, 1, 0);
    ok(!$more_all && $all =~ / 50\n/, 'view-all shows everything');
}
like((approval_text('shell', {command=>"echo ok\e[2K\rrm -rf ~ \x{202e}x"}, 0, 0))[0], qr/\\x\{1b\}\[2K\\x\{d\}rm -rf ~ \\x\{202e\}x/, 'control and bidi characters escaped');
like((approval_text('shell', {command=>'ls'}, 0, 1))[0], qr/\e\[1mRun shell command:/, 'color when enabled');
# Task text: words, piped text, or both.
is(task_text([qw(explain this)], undef), 'explain this', 'task words joined');
is(task_text([], "piped task\n"), "piped task\n", 'piped text alone is the task');
is(task_text(['Explain this error'], "boom\n"), "Explain this error\n\nStandard input:\nboom\n", 'piped text appended to task words');
is(task_text(['task'], " \n"), 'task', 'blank piped text ignored');
# Task prompt: feed raw terminal bytes, check the task and what was drawn.
sub keys_in {
    my ($bytes, $cols) = @_;
    my @chunks = ($bytes);
    my $shown = '';
    open my $out, '>:encoding(UTF-8)', \$shown or die $!;
    my $task = prompt_task(sub { shift @chunks }, $out, $cols // 80);
    close $out;
    $shown = Encode::decode('UTF-8', $shown);
    return ($task, $shown);
}
is((keys_in("fix it\r"))[0], 'fix it', 'typed task submitted on Enter');
is((keys_in("fixx\x7f it\r"))[0], 'fix it', 'backspace deletes a character');
is((keys_in("caf\xc3\xa9\r"))[0], 'café', 'UTF-8 typing');
is((keys_in("\r\rgo\r"))[0], 'go', 'Enter on an empty prompt does nothing');
ok(!defined((keys_in("half typed\x03"))[0]), 'Ctrl-C cancels');
ok(!defined((keys_in("\x04"))[0]), 'Ctrl-D on empty prompt cancels');
ok(!defined((keys_in("no enter"))[0]), 'EOF without Enter cancels');
is((keys_in("junk\x15ok\r"))[0], 'ok', 'Ctrl-U clears');
is((keys_in("a\e[Db\eOAc\r"))[0], 'abc', 'arrow keys ignored');
{
    my ($task, $shown) = keys_in("Explain:\e[200~line 1\r\nline 2\rline 3\e[201~\r");
    is($task, "Explain:\nline 1\nline 2\nline 3\n", 'multi-line paste kept on its own lines, newlines normalized');
    like($shown, qr/> Explain:\[Pasted text #1, 3 lines\]/, 'multi-line paste shown as a placeholder');
    unlike($shown, qr/line 2/, 'pasted text not echoed');
}
is((keys_in("\e[200~one line\e[201~ please\r"))[0], 'one line please', 'single-line paste inline');
like((keys_in("\e[200~" . ('z' x 1500) . "\e[201~\r"))[1], qr/\[Pasted text #1, 1500 characters\]/, 'long single line collapsed');
is((keys_in("x \e[200~a\nb\e[201~\x7f\r"))[0], 'x ', 'backspace removes a whole paste');
like((keys_in("\e[200~a\nb\e[201~\e[200~c\nd\e[201~\r"))[1], qr/#1, 2 lines\]\[Pasted text #2, 2 lines\]/, 'pastes numbered');
like((keys_in(('w' x 25) . "\x7f\r", 10))[1], qr/\e\[2A\r\e\[J> w{22}/, 'redraw moves up over wrapped rows');
# End to end: run the executable against a local server that asks for one write.
sub serve {
    my @bodies = @_;
    my $server = IO::Socket::INET->new(LocalAddr=>'127.0.0.1', LocalPort=>0, Listen=>5, ReuseAddr=>1) or die $!;
    my $pid = fork() // die $!;
    if (!$pid) {
        for my $body (@bodies) {
            my $c = $server->accept or last;
            my $len = 0;
            while (my $line = <$c>) { $len = $1 if $line =~ /^Content-Length:\s*(\d+)/i; last if $line eq "\r\n" }
            read $c, my $ignored, $len;
            print {$c} "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ", length($body), "\r\nConnection: close\r\n\r\n", $body;
            close $c;
        }
        POSIX::_exit(0);
    }
    return ($pid, 'http://127.0.0.1:' . $server->sockport . '/v1');
}
sub run_wallee {
    my ($base, @args) = @_;
    my $out = `WALLEE_BASE_URL=$base WALLEE_MODEL=m '$cwd/wallee' @args </dev/null 2>&1`;
    return ($? >> 8, $out);
}
my $write_call = encode_json({status=>'completed', output=>[{type=>'function_call',id=>'f',call_id=>'c',name=>'write',arguments=>'{"path":"e2e.txt","content":"x"}'}]});
my $final = encode_json({status=>'completed', output=>[{type=>'message',role=>'assistant',content=>[{type=>'output_text',text=>'Done'}]}]});
{
    my ($pid, $base) = serve($write_call, $final);
    my ($code, $out) = run_wallee($base, "'write a file'");
    waitpid $pid, 0;
    is($code, 2, 'one-shot exits 2 when an action was denied');
    like($out, qr/1 tool call\(s\) denied.*--yes/, 'denial reported');
    like($out, qr/Read-only/, 'read-only mode announced');
    ok(!-e 'e2e.txt', 'denied write did not happen');
}
{
    my ($pid, $base) = serve($write_call, $final);
    my ($code) = run_wallee($base, '--yes', "'write a file'");
    waitpid $pid, 0;
    is($code, 0, 'one-shot exits 0 when actions ran');
    ok(-e 'e2e.txt', 'approved write happened');
}
chdir $cwd or die $!;
done_testing;

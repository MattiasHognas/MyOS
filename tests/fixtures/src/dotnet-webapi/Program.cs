// An ASP.NET Core API as its template makes it (a minimal API on
// Kestrel), reached from the host: milestone 12's exit test.
//
//   - It listens on port 8080 and serves /api/hello/{name} (JSON) and
//     /quit.
//   - It then tells the test's peer on the host that it is ready: a line
//     over a connection to the port given as its argument (the peer's
//     echo server, 10.0.2.2 with QEMU's user networking), which the peer
//     sends back.
//   - The peer fetches both through the port QEMU forwards; after /quit
//     the host stops in order and the program exits with 0.
//
// With "0" as the port there is no peer to tell: whoever started it finds
// the port open, asks what it likes for as long as it likes, and ends it
// with /quit (tools/bench measures it so).

using System.Net.Sockets;
using System.Text;
using System.Text.Json.Serialization;

if (args.Length < 1)
{
    Console.WriteLine("webapi: needs the peer's port");
    return 2;
}

var builder = WebApplication.CreateBuilder(args);
builder.WebHost.UseUrls("http://0.0.0.0:8080");
builder.Services.ConfigureHttpJsonOptions(o => o.SerializerOptions.TypeInfoResolverChain.Insert(0, ApiJson.Default));

var app = builder.Build();
var served = 0;
app.MapGet("/api/hello/{name}", (string name, HttpRequest request) =>
{
    served++;
    return new Greeting($"hello {name} from ASP.NET Core on MyOS", request.Headers["X-Asked-By"].ToString(), Environment.ProcessorCount);
});
app.MapGet("/quit", (IHostApplicationLifetime lifetime) =>
{
    lifetime.StopApplication();
    return $"bye after {served}\n";
});
await app.StartAsync();

if (args[0] == "0")
{
    await app.WaitForShutdownAsync();
    return 0;
}

// Ready: say so to the peer, and hear it back.
try
{
    using var client = new TcpClient();
    await client.ConnectAsync("10.0.2.2", int.Parse(args[0]));
    var stream = client.GetStream();
    var line = Encoding.ASCII.GetBytes("http-ready aspnet\n");
    await stream.WriteAsync(line);
    var back = new byte[line.Length];
    await stream.ReadExactlyAsync(back);
    if (!back.AsSpan().SequenceEqual(line))
    {
        Console.WriteLine("webapi: the peer answered something else");
        return 5;
    }
}
catch (Exception e)
{
    Console.WriteLine("webapi: no word to the peer: " + e.Message);
    return 4;
}

var stopped = app.WaitForShutdownAsync();
if (await Task.WhenAny(stopped, Task.Delay(TimeSpan.FromSeconds(60))) != stopped)
{
    Console.WriteLine("webapi: nobody asked for /quit");
    return 6;
}
Console.WriteLine($"webapi: served {served}, done");
return 0;

record Greeting(string Message, string AskedBy, int Cpus);

[JsonSerializable(typeof(Greeting))]
partial class ApiJson : JsonSerializerContext { }

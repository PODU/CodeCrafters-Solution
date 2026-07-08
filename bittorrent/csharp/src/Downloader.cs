using System.Net;
using System.Runtime.CompilerServices;
using Microsoft.Win32.SafeHandles;

/// <summary>
/// Downloads pieces from several peers at once. Pieces sit in a shared queue
/// and each peer gets its own thread that takes the next one. If a peer fails,
/// its piece goes back in the queue for another peer, and that peer is dropped.
/// </summary>
internal sealed class Downloader(Torrent torrent, List<IPEndPoint> peers, bool withExtensions)
{
    private const int MaxPeers = 5;

    public void DownloadPiece(int index, string output) => Download([index], output, 0);

    public void DownloadAll(string output) => Download(Enumerable.Range(0, torrent.PieceHashes.Count).ToList(), output, -1);

    /// <summary>
    /// Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
    /// everything at the start, for single-piece downloads. -1 puts each piece at
    /// its real place in the file.
    /// </summary>
    private void Download(List<int> pieces, string output, long offsetOverride)
    {
        if (peers.Count == 0)
        {
            throw new IOException("the tracker didn't give us any peers");
        }

        var queue = new LinkedList<int>(pieces);
        var remaining = new StrongBox<int>(pieces.Count);
        using (SafeFileHandle file = File.OpenHandle(output, FileMode.Create, FileAccess.Write))
        {
            var workers = new List<Thread>();
            foreach (IPEndPoint peer in peers.Take(MaxPeers))
            {
                var worker = new Thread(() => Work(peer, queue, remaining, file, offsetOverride));
                worker.Start();
                workers.Add(worker);
            }
            foreach (Thread worker in workers)
            {
                worker.Join();
            }
        }

        if (remaining.Value > 0)
        {
            throw new IOException("every peer failed with " + remaining.Value + " piece(s) still missing");
        }
    }

    private void Work(IPEndPoint peer, LinkedList<int> queue, StrongBox<int> remaining, SafeFileHandle file, long offsetOverride)
    {
        try
        {
            using PeerConnection connection = PeerConnection.Open(peer, torrent.InfoHash, withExtensions);
            while (Volatile.Read(ref remaining.Value) > 0)
            {
                // Wait briefly rather than forever, so we notice when other workers have finished everything.
                if (!TryTake(queue, out int index))
                {
                    continue;
                }
                try
                {
                    byte[] piece = connection.DownloadPiece(index, torrent.SizeOfPiece(index), torrent.PieceHashes[index]);
                    long offset = offsetOverride >= 0 ? offsetOverride : (long)index * torrent.PieceLength;
                    RandomAccess.Write(file, piece, offset); // positional writes are safe from several threads
                    Interlocked.Decrement(ref remaining.Value);
                }
                catch
                {
                    lock (queue)
                    {
                        queue.AddFirst(index); // someone else can have a go
                        Monitor.PulseAll(queue);
                    }
                    throw;
                }
            }
        }
        catch (Exception e)
        {
            Console.Error.WriteLine("Giving up on peer " + Tracker.Describe(peer) + ": " + e.Message);
        }
    }

    private static bool TryTake(LinkedList<int> queue, out int index)
    {
        lock (queue)
        {
            if (queue.Count == 0)
            {
                Monitor.Wait(queue, 200);
            }
            if (queue.Count == 0)
            {
                index = -1;
                return false;
            }
            index = queue.First!.Value;
            queue.RemoveFirst();
            return true;
        }
    }
}

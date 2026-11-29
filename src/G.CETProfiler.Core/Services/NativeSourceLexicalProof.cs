using System.Text.RegularExpressions;

namespace GCETRuntimeProfiler.Core.Services;

// Source-only proof shared by the native admission passes and standalone
// generation contracts. No generator, mod catalog or runtime dependency.
internal static class NativeSourceLexicalProof
{
    // Shared lexical admission for native/provider source passes. A binding
    // list, loop variable, anonymous/method parameter or facade mutation
    // is just as ambiguous as a simple "local Game". Input is code-masked.
    private static readonly Regex ShadowGame = new(
        @"\b(?:local|for)\s+(?:[A-Za-z_]\w*\s*,\s*)*Game\b|"+
        @"\bGame\s*(?:,\s*[A-Za-z_]\w*)*\s*=(?!=)|"+
        @"\bGame\s*(?:\.\s*Get[A-Za-z_]\w*|\[[^\]]*\])\s*(?:,\s*[A-Za-z_]\w*)*\s*=(?!=)|"+
        @"\bfunction\s+Game\s*(?:\(|[.:]\s*Get[A-Za-z_]\w*)|"+
        @"\bfunction\s*(?:[A-Za-z_]\w*(?:\s*[.:]\s*[A-Za-z_]\w*)*)?\s*\([^)]*\bGame\b[^)]*\)",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);
    internal static bool HasShadowedGame(string maskedCode)=>ShadowGame.IsMatch(maskedCode);

    /// <summary>Exact-length Lua code mask: remove comments and all string
    /// literals (including Lua long brackets) without changing source spans.</summary>
    internal static string MaskNonCode(string text)
    {
        var chars=text.ToCharArray();
        static void Blank(char[] buf,int a,int b)
        {for(int i=a;i<b;i++)if(buf[i]!='\r'&&buf[i]!='\n')buf[i]=' ';}
        static int LongOpen(string t,int start,out int eq)
        {
            eq=0;if(start>=t.Length||t[start]!='[')return 0;
            int i=start+1;while(i<t.Length&&t[i]=='='){i++;eq++;}
            return i<t.Length&&t[i]=='['?i-start+1:0;
        }
        int n=text.Length;
        for(int i=0;i<n;)
        {
            if(text[i]=='-'&&i+1<n&&text[i+1]=='-')
            {
                int start=i;i+=2;
                int width=LongOpen(text,i,out int eq);
                if(width>0)
                {
                    i+=width;
                    var close="]"+new string('=',eq)+"]";
                    int end=text.IndexOf(close,i,StringComparison.Ordinal);
                    i=end<0?n:end+close.Length;
                }
                else
                {
                    while(i<n&&text[i]!='\n'&&text[i]!='\r')i++;
                }
                Blank(chars,start,i);continue;
            }
            if(text[i]=='"'||text[i]=='\'')
            {
                int start=i;char quote=text[i++];
                while(i<n)
                {
                    if(text[i]=='\\'){i=Math.Min(n,i+2);continue;}
                    if(text[i++]==quote)break;
                }
                Blank(chars,start,i);continue;
            }
            int open=LongOpen(text,i,out int equality);
            if(open>0)
            {
                int start=i;i+=open;
                var close="]"+new string('=',equality)+"]";
                int end=text.IndexOf(close,i,StringComparison.Ordinal);
                i=end<0?n:end+close.Length;
                Blank(chars,start,i);continue;
            }
            i++;
        }
        return new string(chars);
    }
}

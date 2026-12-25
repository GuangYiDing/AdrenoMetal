// SPDX-License-Identifier: MIT
// Pure C++17 host-testable helpers shared by NativeBridgeMetalFrontend.mm:
//  - bounded sanitizer for MTLCompileOptions additionalCompilerArguments
//  - last-wins scanner for CoreImage's -D_CI_HALF_COLOR_ flag
//  - Tier-3 MSL/CoreImage source signature parser used when Apple reflection is unavailable
#ifndef ADRENOMETAL_MSL_SIGNATURE_PARSER_H
#define ADRENOMETAL_MSL_SIGNATURE_PARSER_H

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

static inline std::string m31SanitizeAdditionalCompilerArgs(const char *raw) {
 if(!raw || !*raw)return {};
 static constexpr size_t kMaxExtraLen=4096;
 std::string out;
 out.reserve(std::min<size_t>(strlen(raw),kMaxExtraLen));
 char quote=0;
 bool escaped=false,pendingSpace=false;
 size_t quoteTokenStart=std::string::npos;
 for(const unsigned char *p=(const unsigned char *)raw;*p && out.size()<kMaxExtraLen;++p) {
  const unsigned char ch=*p;
  if(ch=='\t' || ch=='\n' || ch=='\r') {
   if(!quote){if(!out.empty())pendingSpace=true;}
   else out.push_back(' ');
   continue;
  }
  if(ch<0x20 || ch>=0x7f)continue;
  if(!quote && ch==' ') {
   if(!out.empty())pendingSpace=true;
   continue;
  }
  if(pendingSpace) {
   if(out.size()+1>=kMaxExtraLen)break;
   out.push_back(' ');
   pendingSpace=false;
  }
  if(escaped) {
   out.push_back((char)ch);
   escaped=false;
   continue;
  }
  if(ch=='\\' && quote=='"') {
   out.push_back((char)ch);
   escaped=true;
   continue;
  }
  if(ch=='"' || ch=='\'') {
   if(!quote){quote=(char)ch;quoteTokenStart=out.find_last_of(' ');}
   else if(quote==(char)ch){quote=0;quoteTokenStart=std::string::npos;}
  }
  out.push_back((char)ch);
 }
 // Drop an unmatched trailing quote/backslash if truncation cut inside a quoted token.
 if(escaped && !out.empty())out.pop_back();
 if(quote) {
  if(quoteTokenStart==std::string::npos)out.clear();
  else out.resize(quoteTokenStart);
 }
 while(!out.empty() && out.back()==' ')out.pop_back();
 return out;
}

static constexpr uint32_t kM32DataTypeNone    = 0;
static constexpr uint32_t kM32DataTypeStruct  = 1;
static constexpr uint32_t kM32DataTypeTexture = 58;
static constexpr uint32_t kM32DataTypeSampler = 59;
static constexpr uint32_t kM32DataTypePointer = 60;
static constexpr uint32_t kM32DataTypeVoid    = 61;
static constexpr uint32_t kM32ArgTypeBuffer   = 0;
static constexpr uint32_t kM32ArgTypeTexture  = 2;
static constexpr uint32_t kM32ArgTypeSampler  = 3;
static constexpr uint32_t kM32ArgTypeValue    = 18; // 0x12: CoreImage/Metal value/struct param
static constexpr size_t   kM33MaxSourceBytes  = 2u * 1024u * 1024u;
static constexpr size_t   kM33MaxAliasCount   = 256u;
static constexpr unsigned kM33MaxAliasHops    = 8u;

struct M32ParsedParam {
 std::string name;
 uint32_t argType = kM32ArgTypeValue;
 uint32_t dataType = kM32DataTypeNone;
 uint32_t index = 0;
 std::string structTypeName;
};

struct M32ParsedSignature {
 bool found = false;
 uint32_t returnDataType = kM32DataTypeNone;
 std::string returnTypeName;
 std::vector<M32ParsedParam> params;
};

static inline bool m32IsIdentStart(unsigned char c) {
 return (c>='a' && c<='z') || (c>='A' && c<='Z') || c=='_';
}
static inline bool m32IsIdentChar(unsigned char c) {
 return m32IsIdentStart(c) || (c>='0' && c<='9');
}
static inline bool m32IsSpace(unsigned char c) {
 return c==' ' || c=='\t' || c=='\n' || c=='\r' || c=='\f' || c=='\v';
}
static inline std::string m32Trim(const std::string &s) {
 size_t a=0,b=s.size();
 while(a<b && m32IsSpace((unsigned char)s[a]))++a;
 while(b>a && m32IsSpace((unsigned char)s[b-1]))--b;
 return s.substr(a,b-a);
}
static inline bool m33IsReservedTypeKeyword(const std::string &tok) {
 static const char *const kKeywords[]={
  "const","volatile","device","constant","thread","threadgroup","struct","class","typename",
  "enum","union","unsigned","signed","short","long","int","char","float","half","double","void","bool",
  "inline","static","extern","constexpr","restrict","__restrict","__restrict__",
  "kernel","vertex","fragment","visible","stitchable","in","out","inout",
  "uniform","lowp","mediump","highp","precision","metal","coreimage",
  "FUNCTION_ATTRIBUTES","CI_ALWAYS_INLINE"
 };
 for(const char *k:kKeywords)if(tok==k)return true;
 return false;
}
static inline bool m33IsOnlyDeclarationPrefixKeywords(const std::string &s) {
 bool any=false;
 size_t i=0;
 while(i<s.size()) {
  while(i<s.size() && m32IsSpace((unsigned char)s[i]))++i;
  if(i>=s.size())break;
  size_t j=i;
  while(j<s.size() && !m32IsSpace((unsigned char)s[j]))++j;
  const std::string tok=s.substr(i,j-i);
  static const char *const kPrefixes[]={
   "const","volatile","device","constant","thread","threadgroup","struct","class","typename",
   "enum","union","inline","static","extern","constexpr","restrict","__restrict","__restrict__",
   "kernel","vertex","fragment","visible","stitchable","in","out","inout",
   "uniform","lowp","mediump","highp","precision","metal","coreimage",
   "FUNCTION_ATTRIBUTES","CI_ALWAYS_INLINE"
  };
  bool isPrefix=false;
  for(const char *k:kPrefixes)if(tok==k){isPrefix=true;break;}
  if(!isPrefix)return false;
  any=true;
  i=j;
 }
 return any;
}
static inline bool m33HasCiHalfColorFlag(const char *args) {
 if(!args || !*args)return false;
 static constexpr const char kKey[]="-D_CI_HALF_COLOR_";
 static constexpr size_t kLen=sizeof(kKey)-1u;
 // A later definition overrides an earlier one: clang applies -D options left to right.
 bool defined=false;
 const char *p=args;
 while((p=strstr(p,kKey))!=nullptr) {
  const char *token=p;
  const char *after=token+kLen;
  p=after;
  const bool leftOk=(token==args || m32IsSpace((unsigned char)token[-1]) || token[-1]=='"' || token[-1]=='\'');
  if(!leftOk)continue;
  if(*after=='\0' || m32IsSpace((unsigned char)*after) || *after=='"' || *after=='\'') {
   defined=true;
   continue;
  }
  if(*after!='=')continue; // a longer macro name, e.g. -D_CI_HALF_COLOR_EXTRA
  ++after;
  p=after;
  const bool zero=(*after=='0' &&
                   (after[1]=='\0' || m32IsSpace((unsigned char)after[1]) || after[1]=='"' || after[1]=='\''));
  defined=zero?false:(*after!='\0');
 }
 return defined;
}
static inline std::string m32StripCommentsAndPreproc(const char *src,size_t maxBytes) {
 if(!src || !*src)return {};
 size_t rawLen=0;
 while(rawLen<maxBytes && src[rawLen])++rawLen;
 std::string out;
 out.reserve(rawLen);
 bool atLineStart=true;
 for(size_t i=0;i<rawLen;) {
  const char c=src[i];
  // Block comment
  if(c=='/' && i+1<rawLen && src[i+1]=='*') {
   out.push_back(' ');i+=2;
   while(i+1<rawLen && !(src[i]=='*' && src[i+1]=='/')) {
    if(src[i]=='\n')out.push_back('\n');
    ++i;
   }
   i=(i+1<rawLen)?i+2:rawLen;
   continue;
  }
  // Line comment
  if(c=='/' && i+1<rawLen && src[i+1]=='/') {
   while(i<rawLen && src[i]!='\n')++i;
   continue;
  }
  // Preprocessor directive at line start (handling backslash line continuations)
  if(atLineStart && c=='#') {
   while(i<rawLen) {
    if(src[i]=='\\' && i+1<rawLen && src[i+1]=='\n'){out.push_back('\n');i+=2;continue;}
    if(src[i]=='\\' && i+2<rawLen && src[i+1]=='\r' && src[i+2]=='\n'){out.push_back('\n');i+=3;continue;}
    if(src[i]=='\n'){out.push_back('\n');++i;break;}
    ++i;
   }
   atLineStart=true;
   continue;
  }
  // String literal: keep "C" for `extern "C"`, neutralize everything else to spaces
  if(c=='"' || c=='\'') {
   const char q=c;
   const bool isExternC=(q=='"' && i+2<rawLen && src[i+1]=='C' && src[i+2]=='"');
   if(isExternC) {
    out.append("\"C\"");i+=3;atLineStart=false;continue;
   }
   out.push_back(' ');++i;
   while(i<rawLen && src[i]!=q) {
    if(src[i]=='\\' && i+1<rawLen)i+=2;
    else {if(src[i]=='\n')out.push_back('\n');++i;}
   }
   if(i<rawLen)++i;
   atLineStart=false;
   continue;
  }
  out.push_back(c);
  if(c=='\n')atLineStart=true;
  else if(!m32IsSpace((unsigned char)c))atLineStart=false;
  ++i;
 }
 return out;
}
static inline size_t m33SkipParenKeyword(const std::string &in,size_t pos,const char *kw) {
 const size_t klen=strlen(kw);
 if(pos+klen>in.size() || in.compare(pos,klen,kw)!=0)return pos;
 if(pos>0 && m32IsIdentChar((unsigned char)in[pos-1]))return pos;
 size_t j=pos+klen;
 if(j<in.size() && m32IsIdentChar((unsigned char)in[j]))return pos;
 while(j<in.size() && m32IsSpace((unsigned char)in[j]))++j;
 if(j>=in.size() || in[j]!='(')return pos;
 int depth=1;++j;
 while(j<in.size() && depth>0) {
  if(in[j]=='(')++depth;
  else if(in[j]==')')--depth;
  ++j;
 }
 return (depth==0)?j:pos;
}
static inline std::string m32StripBrackets(const std::string &in,std::string *extractedAttrs) {
 std::string out;
 out.reserve(in.size());
 for(size_t i=0;i<in.size();) {
  if(i+1<in.size() && in[i]=='[' && in[i+1]=='[') {
   size_t depth=2,j=i+2;
   while(j<in.size() && depth>0) {
    if(in[j]=='[')++depth;
    else if(in[j]==']')--depth;
    ++j;
   }
   if(extractedAttrs) {
    if(!extractedAttrs->empty())extractedAttrs->push_back(' ');
    extractedAttrs->append(in.substr(i,j-i));
   }
   out.push_back(' ');
   i=j;
   continue;
  }
  const size_t afterAttr=m33SkipParenKeyword(in,i,"__attribute__");
  if(afterAttr>i){out.push_back(' ');i=afterAttr;continue;}
  const size_t afterAlign=m33SkipParenKeyword(in,i,"alignas");
  if(afterAlign>i){out.push_back(' ');i=afterAlign;continue;}
  out.push_back(in[i++]);
 }
 return out;
}
static inline bool m32ParseAttrIndex(const std::string &attrs,const char *key,uint32_t &outIdx) {
 const size_t klen=strlen(key);
 size_t pos=0;
 while((pos=attrs.find(key,pos))!=std::string::npos) {
  const bool leftOk=(pos==0 || !m32IsIdentChar((unsigned char)attrs[pos-1]));
  size_t p=pos+klen;
  while(p<attrs.size() && m32IsSpace((unsigned char)attrs[p]))++p;
  if(leftOk && p<attrs.size() && attrs[p]=='(') {
   ++p;
   while(p<attrs.size() && m32IsSpace((unsigned char)attrs[p]))++p;
   if(p<attrs.size() && attrs[p]>='0' && attrs[p]<='9') {
    unsigned long v=0;
    while(p<attrs.size() && attrs[p]>='0' && attrs[p]<='9') {
     v=v*10u+(unsigned long)(attrs[p]-'0');
     if(v>1024u)v=1024u;
     ++p;
    }
    outIdx=(uint32_t)v;
    return true;
   }
  }
  pos+=klen;
 }
 return false;
}
static inline bool m32IsSystemBuiltinAttr(const std::string &attrs) {
 if(attrs.empty())return false;
 static const char *const kBuiltins[]={
  "stage_in","position","vertex_id","instance_id","base_vertex","base_instance",
  "thread_position_in_grid","thread_position_in_threadgroup","threadgroup_position_in_grid",
  "threads_per_grid","threads_per_threadgroup","thread_index_in_threadgroup",
  "thread_index_in_simdgroup","simdgroup_index_in_threadgroup","front_facing",
  "sample_id","sample_mask","point_coord","render_target_array_index","viewport_array_index",
  "color(","depth(","barycentric_coord","primitive_id"
 };
 for(const char *b:kBuiltins)if(attrs.find(b)!=std::string::npos)return true;
 return false;
}
static inline std::string m33CanonicalCiPrefix(const std::string &raw) {
 std::string t=raw;
 if(t.size()>2 && t[0]==':' && t[1]==':')t=t.substr(2);
 if(t.rfind("ci::",0)==0)return "coreimage::"+t.substr(4);
 return t;
}
static inline std::string m33StripKnownNamespace(const std::string &raw) {
 std::string t=raw;
 if(t.size()>2 && t[0]==':' && t[1]==':')t=t.substr(2);
 if(t=="metal::sampler")return t;
 if(t.rfind("metal::",0)==0)return t.substr(7);
 if(t.rfind("coreimage::",0)==0)return t.substr(11);
 if(t.rfind("ci::",0)==0)return t.substr(4);
 return t;
}
static inline uint32_t m33ScalarOrVecDataType(const std::string &raw,bool ciHalfColor) {
 if(raw=="metal::sampler")return kM32DataTypeSampler;
 const std::string t=m33StripKnownNamespace(raw);
 if(t=="vec2")return ciHalfColor?17u:4u;
 if(t=="vec3")return ciHalfColor?18u:5u;
 if(t=="vec4")return ciHalfColor?19u:6u;
 if(t=="__sample" || t=="__color")return ciHalfColor?19u:6u;
 struct Entry { const char *name; uint32_t dt; };
 static const Entry kTable[]={
  {"void",kM32DataTypeVoid},
  {"sample_t",6},{"sample_h",19},
  {"float",3},{"float2",4},{"float3",5},{"float4",6},
  {"packed_float2",4},{"packed_float3",5},{"packed_float4",6},
  {"float2x2",7},{"float2x3",8},{"float2x4",9},
  {"float3x2",10},{"float3x3",11},{"float3x4",12},
  {"float4x2",13},{"float4x3",14},{"float4x4",15},
  {"mat2",7},{"mat3",11},{"mat4",15},
  {"half",16},{"half2",17},{"half3",18},{"half4",19},
  {"hvec2",17},{"hvec3",18},{"hvec4",19},
  {"packed_half2",17},{"packed_half3",18},{"packed_half4",19},
  {"half2x2",20},{"half2x3",21},{"half2x4",22},
  {"half3x2",23},{"half3x3",24},{"half3x4",25},
  {"half4x2",26},{"half4x3",27},{"half4x4",28},
  {"hmat2",20},{"hmat3",24},{"hmat4",28},
  {"int",29},{"int32_t",29},{"int2",30},{"int3",31},{"int4",32},
  {"ivec2",30},{"ivec3",31},{"ivec4",32},
  {"uint",33},{"uint32_t",33},{"uint2",34},{"uint3",35},{"uint4",36},
  {"uvec2",34},{"uvec3",35},{"uvec4",36},
  {"short",37},{"int16_t",37},{"short2",38},{"short3",39},{"short4",40},
  {"ushort",41},{"uint16_t",41},{"ushort2",42},{"ushort3",43},{"ushort4",44},
  {"char",45},{"int8_t",45},{"char2",46},{"char3",47},{"char4",48},
  {"uchar",49},{"uint8_t",49},{"uchar2",50},{"uchar3",51},{"uchar4",52},
  {"bool",53},{"bool2",54},{"bool3",55},{"bool4",56},
  {"bvec2",54},{"bvec3",55},{"bvec4",56},
 };
 for(const auto &e:kTable)if(t==e.name)return e.dt;
 return kM32DataTypeNone;
}
static inline std::string m33CoreImageStructName(const std::string &raw,bool ciContext,bool ciHalfColor) {
 const std::string t=m33CanonicalCiPrefix(raw);
 if(t=="hsampler" || t=="coreimage::hsampler")return "coreimage::sampler_h";
 if(t=="coreimage::sampler" || t=="coreimage::Sampler" || (ciContext && (t=="sampler" || t=="Sampler")))
  return ciHalfColor?"coreimage::sampler_h":"coreimage::sampler";
 if(t=="coreimage::sampler_h" || t=="coreimage::Sampler_h" || (ciContext && (t=="sampler_h" || t=="Sampler_h")))
  return "coreimage::sampler_h";
 if(t=="coreimage::destination" || t=="coreimage::Destination" || (ciContext && (t=="destination" || t=="Destination")))
  return ciHalfColor?"coreimage::priv::destination_h":"coreimage::destination";
 if(t=="coreimage::priv::destination" || t=="coreimage::priv::Destination")
  return ciHalfColor?"coreimage::priv::destination_h":"coreimage::priv::destination";
 if(t=="coreimage::priv::destination_h" || t=="coreimage::priv::Destination_h" ||
    t=="coreimage::destination_h" || t=="coreimage::Destination_h" ||
    (ciContext && (t=="destination_h" || t=="Destination_h")))
  return "coreimage::priv::destination_h";
 if(t=="coreimage::group::destination" || t=="coreimage::group::Destination")
  return ciHalfColor?"coreimage::group::destination_h":"coreimage::group::destination";
 if(t=="coreimage::group::destination_h" || t=="coreimage::group::Destination_h")
  return "coreimage::group::destination_h";
 return {};
}
static inline bool m33IsMetalTextureName(const std::string &raw) {
 const std::string bare=m33StripKnownNamespace(raw);
 return bare.rfind("texture1d",0)==0 || bare.rfind("texture2d",0)==0 ||
        bare.rfind("texture3d",0)==0 || bare.rfind("texturecube",0)==0 ||
        bare.rfind("depth2d",0)==0 || bare.rfind("depthcube",0)==0 ||
        bare=="sampler2D" || bare=="hsampler2D";
}
static inline std::string m32NormalizeTypeTokens(const std::string &raw,bool &isPtrOrRef,bool &isMetalTexture) {
 isPtrOrRef=false;
 isMetalTexture=false;
 std::string noAttr=m32StripBrackets(raw,nullptr);
 // Strip template arguments <...> while noting texture* templates
 std::string collapsed;
 collapsed.reserve(noAttr.size());
 int angleDepth=0;
 for(size_t i=0;i<noAttr.size();++i) {
  const char c=noAttr[i];
  if(c=='<'){++angleDepth;continue;}
  if(c=='>'){if(angleDepth>0)--angleDepth;continue;}
  if(angleDepth>0)continue;
  if(c=='*' || c=='&'){isPtrOrRef=true;collapsed.push_back(' ');continue;}
  collapsed.push_back(c);
 }
 // Tokenize and drop storage/cv/CIKL qualifiers
 std::vector<std::string> toks;
 for(size_t i=0;i<collapsed.size();) {
  while(i<collapsed.size() && m32IsSpace((unsigned char)collapsed[i]))++i;
  if(i>=collapsed.size())break;
  size_t j=i;
  while(j<collapsed.size() && !m32IsSpace((unsigned char)collapsed[j]))++j;
  std::string tok=collapsed.substr(i,j-i);
  i=j;
  if(tok=="const" || tok=="volatile" || tok=="device" || tok=="constant" ||
     tok=="thread" || tok=="threadgroup" || tok=="inline" || tok=="static" ||
     tok=="extern" || tok=="\"C\"" || tok=="kernel" || tok=="vertex" || tok=="fragment" ||
     tok=="struct" || tok=="class" || tok=="typename" || tok=="constexpr" ||
     tok=="FUNCTION_ATTRIBUTES" || tok=="CI_ALWAYS_INLINE" ||
     tok=="visible" || tok=="stitchable" || tok=="in" || tok=="out" || tok=="inout" ||
     tok=="uniform" || tok=="lowp" || tok=="mediump" || tok=="highp" || tok=="precision" ||
     tok=="restrict" || tok=="__restrict" || tok=="__restrict__" || tok=="__table") continue;
  toks.push_back(tok);
 }
 if(toks.empty())return {};
 // Handle "unsigned int" -> "uint", "unsigned short" -> "ushort", "unsigned char" -> "uchar"
 if(toks.size()>=2 && toks[0]=="unsigned") {
  if(toks[1]=="int")return "uint";
  if(toks[1]=="short")return "ushort";
  if(toks[1]=="char")return "uchar";
 }
 if(toks.size()>=2 && toks[0]=="signed") {
  if(toks[1]=="int")return "int";
  if(toks[1]=="short")return "short";
  if(toks[1]=="char")return "char";
 }
 if(toks.size()==1 && toks[0]=="unsigned")return "uint";
 if(toks.size()==1 && toks[0]=="signed")return "int";
 std::string t=toks.back();
 if(t.size()>2 && t[0]==':' && t[1]==':')t=t.substr(2);
 if(m33IsMetalTextureName(t)) {
  isMetalTexture=true;
  return m33StripKnownNamespace(t);
 }
 if(t=="metal::sampler")return t;
 if(t.rfind("metal::",0)==0)return t.substr(7);
 return t;
}
struct M33TypeAlias {
 std::string alias;
 std::string target;
};
static inline bool m33IsProtectedBuiltinType(const std::string &name) {
 if(m33ScalarOrVecDataType(name,false)!=kM32DataTypeNone)return true;
 if(!m33CoreImageStructName(name,true,false).empty())return true;
 if(m33IsMetalTextureName(name))return true;
 return false;
}
static inline bool m33IsSimpleIdent(const std::string &s) {
 if(s.empty() || !m32IsIdentStart((unsigned char)s[0]))return false;
 for(size_t i=1;i<s.size();++i)if(!m32IsIdentChar((unsigned char)s[i]))return false;
 return true;
}
static inline void m33RecordAlias(std::vector<M33TypeAlias> &aliases,const std::string &alias,const std::string &target) {
 if(!m33IsSimpleIdent(alias) || target.empty() || alias==target)return;
 if(m33IsProtectedBuiltinType(alias))return;
 for(auto &e:aliases) {
  if(e.alias==alias){e.target=target;return;}
 }
 if(aliases.size()<kM33MaxAliasCount)aliases.push_back({alias,target});
}
static inline std::vector<M33TypeAlias> m33CollectTypeAliases(const std::string &clean) {
 std::vector<M33TypeAlias> aliases;
 size_t start=0;
 for(size_t i=0;i<=clean.size();++i) {
  const char c=(i<clean.size())?clean[i]:';';
  if(c!=';' && c!='{' && c!='}')continue;
  if(c==';' && i>start) {
   const std::string stmt=m32Trim(clean.substr(start,i-start));
   if(stmt.size()>8 && stmt.size()<256 &&
      stmt.find('(')==std::string::npos && stmt.find(')')==std::string::npos &&
      stmt.find(',')==std::string::npos) {
    if(stmt.compare(0,7,"typedef")==0 && m32IsSpace((unsigned char)stmt[7]) &&
       stmt.find('=')==std::string::npos) {
     std::string body=m32Trim(stmt.substr(7));
     size_t end=body.size();
     while(end>0 && m32IsIdentChar((unsigned char)body[end-1]))--end;
     const std::string alias=body.substr(end);
     const std::string targetRaw=m32Trim(body.substr(0,end));
     bool p=false,tx=false;
     const std::string target=m32NormalizeTypeTokens(targetRaw,p,tx);
     if(!p && !target.empty())m33RecordAlias(aliases,alias,target);
    } else if(stmt.compare(0,5,"using")==0 && m32IsSpace((unsigned char)stmt[5])) {
     const size_t eq=stmt.find('=');
     if(eq!=std::string::npos) {
      const std::string alias=m32Trim(stmt.substr(5,eq-5));
      const std::string targetRaw=m32Trim(stmt.substr(eq+1));
      bool p=false,tx=false;
      const std::string target=m32NormalizeTypeTokens(targetRaw,p,tx);
      if(!p && !target.empty())m33RecordAlias(aliases,alias,target);
     }
    }
   }
  }
  start=i+1;
 }
 return aliases;
}
static inline std::string m33ResolveAlias(const std::string &name,const std::vector<M33TypeAlias> &aliases,bool &isMetalTexture) {
 if(aliases.empty() || name.empty())return name;
 std::string cur=name;
 for(unsigned hop=0;hop<kM33MaxAliasHops;++hop) {
  if(m33IsMetalTextureName(cur)){isMetalTexture=true;return m33StripKnownNamespace(cur);}
  if(m33ScalarOrVecDataType(cur,false)!=kM32DataTypeNone || !m33CoreImageStructName(cur,true,false).empty())return cur;
  const std::string bare=m33StripKnownNamespace(cur);
  const std::string *next=nullptr;
  for(const auto &a:aliases) {
   if(a.alias==cur || a.alias==bare){next=&a.target;break;}
  }
  if(!next || *next==cur)break;
  cur=*next;
 }
 if(m33IsMetalTextureName(cur)){isMetalTexture=true;return m33StripKnownNamespace(cur);}
 return cur;
}
static inline M32ParsedSignature m33ParseMslFunctionSignatureCore(
    const std::string &clean,const std::vector<M33TypeAlias> &aliases,
    const std::string &wanted,uint32_t functionType,bool ciContext,bool ciHalfColor) {
 M32ParsedSignature result;
 const size_t wlen=wanted.size();
 if(clean.empty() || wlen==0)return result;
 struct Candidate {
  std::string retRaw;
  size_t paramStart=0,paramEnd=0;
  bool isDef=false;
 };
 Candidate bestDef,bestDecl;
 bool hasDef=false,hasDecl=false;
 size_t pos=0;
 while((pos=clean.find(wanted,pos))!=std::string::npos) {
  const size_t nameEnd=pos+wlen;
  const bool leftOk=(pos==0 || !m32IsIdentChar((unsigned char)clean[pos-1]));
  const bool rightOk=(nameEnd==clean.size() || !m32IsIdentChar((unsigned char)clean[nameEnd]));
  pos=nameEnd;
  if(!leftOk || !rightOk)continue;
  // Skip member access `.name` / `->name`
  size_t back=pos-wlen;
  while(back>0 && m32IsSpace((unsigned char)clean[back-1]))--back;
  if(back>0 && (clean[back-1]=='.' || (back>=2 && clean[back-2]=='-' && clean[back-1]=='>')))continue;
  // Next non-space must be '('
  size_t lp=nameEnd;
  while(lp<clean.size() && m32IsSpace((unsigned char)clean[lp]))++lp;
  if(lp>=clean.size() || clean[lp]!='(')continue;
  // Match balanced ')'
  int pDepth=1;
  size_t rp=lp+1;
  while(rp<clean.size() && pDepth>0) {
   if(clean[rp]=='(')++pDepth;
   else if(clean[rp]==')')--pDepth;
   ++rp;
  }
  if(pDepth!=0)continue;
  const size_t paramStart=lp+1,paramEnd=rp-1;
  // Check what follows ')': skip whitespace, const, noexcept, [[...]], __attribute__((...))
  size_t after=rp;
  while(after<clean.size()) {
   while(after<clean.size() && m32IsSpace((unsigned char)clean[after]))++after;
   if(after+1<clean.size() && clean[after]=='[' && clean[after+1]=='[') {
    int bd=2;after+=2;
    while(after<clean.size() && bd>0){if(clean[after]=='[')++bd;else if(clean[after]==']')--bd;++after;}
    continue;
   }
   const size_t nextAttr=m33SkipParenKeyword(clean,after,"__attribute__");
   if(nextAttr>after){after=nextAttr;continue;}
   if(clean.compare(after,5,"const")==0 && (after+5>=clean.size() || !m32IsIdentChar((unsigned char)clean[after+5]))){after+=5;continue;}
   if(clean.compare(after,8,"noexcept")==0 && (after+8>=clean.size() || !m32IsIdentChar((unsigned char)clean[after+8]))){after+=8;continue;}
   break;
  }
  if(after>=clean.size() || (clean[after]!='{' && clean[after]!=';'))continue;
  const bool isDef=(clean[after]=='{');
  // Scan backward from name start to find return type span (stop at ; { } or single :)
  size_t rs=pos-wlen;
  while(rs>0) {
   const char ch=clean[rs-1];
   if(ch==';' || ch=='{' || ch=='}')break;
   if(ch==':' && (rs<2 || clean[rs-2]!=':') && (rs>=clean.size() || clean[rs]!=':'))break;
   --rs;
  }
  std::string retSpan=m32Trim(clean.substr(rs,(pos-wlen)-rs));
  // If name was qualified e.g. `coreimage::myKernel`, strip trailing `coreimage::` from retSpan
  if(retSpan.size()>=2 && retSpan.compare(retSpan.size()-2,2,"::")==0) {
   size_t q=retSpan.size()-2;
   while(q>0 && (m32IsIdentChar((unsigned char)retSpan[q-1]) || retSpan[q-1]==':'))--q;
   retSpan=m32Trim(retSpan.substr(0,q));
  }
  if(retSpan.empty())continue;
  // Must classify as a valid return type (rejects statements like `return foo()`)
  bool rPtr=false,rTex=false;
  std::string normRet=m32NormalizeTypeTokens(retSpan,rPtr,rTex);
  if(normRet.empty() || normRet=="return" || normRet=="else" || normRet=="case")continue;
  normRet=m33ResolveAlias(normRet,aliases,rTex);
  const uint32_t retDt=m33ScalarOrVecDataType(normRet,ciHalfColor);
  const std::string retCi=m33CoreImageStructName(normRet,ciContext,ciHalfColor);
  if(retDt==kM32DataTypeNone && retCi.empty() && !rTex && !rPtr)continue;
  Candidate cand{retSpan,paramStart,paramEnd,isDef};
  if(isDef){bestDef=cand;hasDef=true;}
  else {bestDecl=cand;hasDecl=true;}
 }
 if(!hasDef && !hasDecl)return result;
 const Candidate &chosen=hasDef?bestDef:bestDecl;
 {
  bool rPtr=false,rTex=false;
  std::string normRet=m32NormalizeTypeTokens(chosen.retRaw,rPtr,rTex);
  normRet=m33ResolveAlias(normRet,aliases,rTex);
  const std::string retCi=m33CoreImageStructName(normRet,ciContext,ciHalfColor);
  if(!retCi.empty()){result.returnDataType=kM32DataTypeStruct;result.returnTypeName=retCi;}
  else if(rTex){result.returnDataType=kM32DataTypeTexture;}
  else {result.returnDataType=m33ScalarOrVecDataType(normRet,ciHalfColor);}
 }
 result.found=true;
 // Split parameter list on top-level commas
 const std::string plist=m32Trim(clean.substr(chosen.paramStart,chosen.paramEnd-chosen.paramStart));
 if(plist.empty() || plist=="void")return result;
 std::vector<std::string> items;
 {
  int ad=0,pd=0,bd=0;
  size_t s=0;
  for(size_t i=0;i<=plist.size();++i) {
   const char c=(i<plist.size())?plist[i]:',';
   if(c=='<')++ad;
   else if(c=='>'){if(ad>0)--ad;}
   else if(c=='(')++pd;
   else if(c==')'){if(pd>0)--pd;}
   else if(c=='[')++bd;
   else if(c==']'){if(bd>0)--bd;}
   else if(c==',' && ad==0 && pd==0 && bd==0) {
    items.push_back(m32Trim(plist.substr(s,i-s)));
    s=i+1;
   }
  }
 }
 uint32_t seqIdx=0;
 for(const std::string &rawItem:items) {
  if(rawItem.empty())continue;
  std::string attrs;
  std::string noAttr=m32StripBrackets(rawItem,&attrs);
  if(m32IsSystemBuiltinAttr(attrs))continue;
  // Strip trailing default argument `= ...`
  {
   int ad=0,pd=0;
   for(size_t i=0;i<noAttr.size();++i) {
    if(noAttr[i]=='<')++ad;
    else if(noAttr[i]=='>'){if(ad>0)--ad;}
    else if(noAttr[i]=='(')++pd;
    else if(noAttr[i]==')'){if(pd>0)--pd;}
    else if(noAttr[i]=='=' && ad==0 && pd==0){noAttr=noAttr.substr(0,i);break;}
   }
  }
  noAttr=m32Trim(noAttr);
  if(noAttr.empty() || noAttr=="void")continue;
  // Separate trailing parameter identifier from type (respecting `type name`, `type *name`, `type &name`, unnamed `type`)
  std::string pName,typePart=noAttr;
  {
   size_t end=noAttr.size();
   while(end>0 && noAttr[end-1]==']') {
    size_t lb=noAttr.rfind('[',end-1);
    if(lb==std::string::npos)break;
    end=lb;
    while(end>0 && m32IsSpace((unsigned char)noAttr[end-1]))--end;
   }
   size_t idEnd=end,idStart=end;
   while(idStart>0 && m32IsIdentChar((unsigned char)noAttr[idStart-1]))--idStart;
   const std::string candName=noAttr.substr(idStart,idEnd-idStart);
   const std::string before=m32Trim(noAttr.substr(0,idStart));
   const bool beforeEndsWithScope=before.size()>=2 && before[before.size()-1]==':' && before[before.size()-2]==':';
   const bool candIsReserved=m33IsReservedTypeKeyword(candName);
   const bool beforeOnlyPrefixes=m33IsOnlyDeclarationPrefixKeywords(before);
   if(!before.empty() && !candName.empty() && m32IsIdentStart((unsigned char)candName[0]) &&
      !candIsReserved && !beforeEndsWithScope && !beforeOnlyPrefixes) {
    pName=candName;
    typePart=before;
   } else {
    pName="arg"+std::to_string(seqIdx);
    typePart=noAttr.substr(0,end);
   }
  }
  bool isPtrOrRef=false,isTex=false;
  std::string normType=m32NormalizeTypeTokens(typePart,isPtrOrRef,isTex);
  if(normType.empty())continue;
  normType=m33ResolveAlias(normType,aliases,isTex);
  uint32_t explicitIdx=seqIdx;
  const bool hasBufAttr=m32ParseAttrIndex(attrs,"buffer",explicitIdx);
  const bool hasTexAttr=!hasBufAttr && m32ParseAttrIndex(attrs,"texture",explicitIdx);
  const bool hasSmpAttr=!hasBufAttr && !hasTexAttr && m32ParseAttrIndex(attrs,"sampler",explicitIdx);
  const std::string ciStruct=m33CoreImageStructName(normType,ciContext,ciHalfColor);
  if(!ciStruct.empty()) {
   if(functionType!=5u && (ciStruct=="coreimage::sampler" || ciStruct=="coreimage::sampler_h")) {
    // Legacy -fcikernel (functionType != 5) lowers coreimage::sampler into 4 args:
    // texture2d (58), metal::sampler (59), constant float4x4& (60), float2 (4).
    result.params.push_back({pName+"_t",kM32ArgTypeValue,kM32DataTypeTexture,seqIdx++,{}});
    result.params.push_back({pName+"_s",kM32ArgTypeValue,kM32DataTypeSampler,seqIdx++,{}});
    result.params.push_back({pName+"_m",kM32ArgTypeValue,kM32DataTypePointer,seqIdx++,{}});
    result.params.push_back({pName+"_dc",kM32ArgTypeValue,4u,seqIdx++,{}});
   } else {
    result.params.push_back({pName,kM32ArgTypeValue,kM32DataTypeStruct,seqIdx++,ciStruct});
   }
   continue;
  }
  if(hasTexAttr || isTex) {
   result.params.push_back({pName,kM32ArgTypeTexture,kM32DataTypeTexture,hasTexAttr?explicitIdx:seqIdx,{}});
   ++seqIdx;
   continue;
  }
  if(hasSmpAttr) {
   result.params.push_back({pName,kM32ArgTypeSampler,kM32DataTypeSampler,explicitIdx,{}});
   ++seqIdx;
   continue;
  }
  if(hasBufAttr) {
   result.params.push_back({pName,kM32ArgTypeBuffer,kM32DataTypePointer,explicitIdx,{}});
   ++seqIdx;
   continue;
  }
  const uint32_t dt=m33ScalarOrVecDataType(normType,ciHalfColor);
  if(dt!=kM32DataTypeNone) {
   const uint32_t effDt=(isPtrOrRef && dt!=kM32DataTypeSampler && (functionType==4u || functionType==5u))?kM32DataTypePointer:dt;
   result.params.push_back({pName,kM32ArgTypeValue,effDt,seqIdx++,{}});
  } else if(isPtrOrRef) {
   result.params.push_back({pName,(functionType==4u || functionType==5u)?kM32ArgTypeValue:kM32ArgTypeBuffer,kM32DataTypePointer,seqIdx++,{}});
  } else {
   result.params.push_back({pName,kM32ArgTypeValue,kM32DataTypeStruct,seqIdx++,normType});
  }
 }
 return result;
}
static inline M32ParsedSignature m33ParseMslFunctionSignature(
    const char *source,const char *funcName,uint32_t functionType,bool ciHalfColor) {
 M32ParsedSignature empty;
 if(!source || !*source || !funcName || !*funcName)return empty;
 const std::string clean=m32StripCommentsAndPreproc(source,kM33MaxSourceBytes);
 if(clean.empty())return empty;
 const bool ciContext=(strstr(source,"coreimage")!=nullptr || strstr(source,"CIKERNELMETALLIB")!=nullptr ||
                       strstr(source,"__ci_client_namespace__")!=nullptr || strstr(source,"__sample")!=nullptr ||
                       functionType==4u || functionType==5u);
 const std::vector<M33TypeAlias> aliases=m33CollectTypeAliases(clean);
 const std::string wanted(funcName);
 M32ParsedSignature sig=m33ParseMslFunctionSignatureCore(clean,aliases,wanted,functionType,ciContext,ciHalfColor);
 if(!sig.found) {
  const size_t sep=wanted.rfind("::");
  if(sep!=std::string::npos && sep+2<wanted.size()) {
   sig=m33ParseMslFunctionSignatureCore(clean,aliases,wanted.substr(sep+2),functionType,ciContext,ciHalfColor);
  }
 }
 return sig;
}

#endif // ADRENOMETAL_MSL_SIGNATURE_PARSER_H
